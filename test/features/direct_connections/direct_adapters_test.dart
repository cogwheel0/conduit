import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/models/direct_remote_model.dart';
import 'package:conduit_core/features/direct_connections/models/ollama_keep_alive.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_cloud_tools.dart';
import 'package:conduit_core/features/direct_connections/services/openai_compatible_adapter.dart';
import 'package:conduit_core/utils/usage_summary.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'successful pooled completions reuse one keep-alive connection',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final remotePorts = <int>{};
      final serverErrors = <Object>[];
      var requestCount = 0;
      final handledBoth = Completer<void>();
      final subscription = server.listen((request) async {
        try {
          remotePorts.add(request.connectionInfo!.remotePort);
          await request.drain<void>();
          request.response
            ..statusCode = HttpStatus.ok
            ..persistentConnection = true;
          request.response.headers.contentType = ContentType(
            'text',
            'event-stream',
            charset: 'utf-8',
          );
          request.response.write(
            'data: {"choices":[{"delta":{"content":"ok"}}]}\n\n',
          );
          request.response.write('data: [DONE]\n\n');
          await request.response.close();
        } catch (error) {
          serverErrors.add(error);
        } finally {
          requestCount++;
          if (requestCount == 2 && !handledBoth.isCompleted) {
            handledBoth.complete();
          }
        }
      });
      final pool = DirectHttpClientPool();
      final adapter = OpenAiCompatibleAdapter(clientPool: pool);
      addTearDown(() async {
        adapter.dispose();
        pool.dispose();
        await subscription.cancel();
        await server.close(force: true);
      });
      final profile = DirectConnectionProfile(
        id: 'keep-alive-profile',
        name: 'Keep alive',
        adapterKey: kOpenAiCompatibleAdapterKey,
        baseUrl: 'http://${server.address.address}:${server.port}/v1',
      );
      final request = DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      );

      for (var index = 0; index < 2; index++) {
        final run = adapter.startCompletion(profile, request);
        final events = await run.events.toList().timeout(
          const Duration(seconds: 5),
        );
        await run.done.timeout(const Duration(seconds: 5));
        expect(events.whereType<DirectContentDelta>().single.content, 'ok');
        expect(events.whereType<DirectStreamDone>(), hasLength(1));
        expect(events.whereType<DirectStreamError>(), isEmpty);
      }
      await handledBoth.future.timeout(const Duration(seconds: 5));

      expect(serverErrors, isEmpty, reason: 'responses must not be aborted');
      expect(requestCount, 2);
      expect(
        remotePorts,
        hasLength(1),
        reason: 'both completions should share one accepted TCP connection',
      );
    },
  );

  test(
    'adapters reject invalid completion limits before creating a client or run',
    () {
      var clientCreations = 0;
      Dio factory(DirectConnectionProfile _) {
        clientCreations++;
        return Dio();
      }

      final request = DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      );
      final invalidStarts = <void Function()>[
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          streamIdleTimeout: Duration.zero,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          streamMaxDuration: Duration.zero,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          maxStreamBytes: 0,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          maxStreamCharacters: 0,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          maxStreamEvents: 0,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          maxSseLineCharacters: 0,
        ).startCompletion(_openAiProfile(), request),
        () => OpenAiCompatibleAdapter(
          dioFactory: factory,
          maxSseFrameDataCharacters: 0,
        ).startCompletion(_openAiProfile(), request),
        () => OllamaAdapter(
          dioFactory: factory,
          streamIdleTimeout: Duration.zero,
        ).startCompletion(_ollamaProfile(), request),
        () => OllamaAdapter(
          dioFactory: factory,
          streamMaxDuration: Duration.zero,
        ).startCompletion(_ollamaProfile(), request),
        () => OllamaAdapter(
          dioFactory: factory,
          maxStreamBytes: 0,
        ).startCompletion(_ollamaProfile(), request),
        () => OllamaAdapter(
          dioFactory: factory,
          maxStreamCharacters: 0,
        ).startCompletion(_ollamaProfile(), request),
        () => OllamaAdapter(
          dioFactory: factory,
          maxStreamEvents: 0,
        ).startCompletion(_ollamaProfile(), request),
      ];

      for (final start in invalidStarts) {
        expect(start, throwsA(isA<ArgumentError>()));
      }
      expect(clientCreations, 0);
    },
  );

  for (final protocol in const ['OpenAI Chat', 'OpenAI Responses', 'Ollama']) {
    test(
      '$protocol rejects requests emptied by non-user image suppression',
      () async {
        final http = _QueuedAdapter(const <_Reply>[]);
        final request = DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [
            DirectChatMessage(
              role: 'system',
              parts: const [DirectImagePart('data:image/png;base64,c3lzdGVt')],
            ),
            DirectChatMessage(
              role: 'assistant',
              parts: const [
                DirectImagePart('data:image/png;base64,YXNzaXN0YW50'),
              ],
            ),
          ],
        );

        late final DirectCompletionRun run;
        if (protocol == 'Ollama') {
          run = OllamaAdapter(
            dioFactory: (_) => _dio(http),
            closeClients: false,
          ).startCompletion(_ollamaProfile(), request);
        } else {
          run =
              OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              ).startCompletion(
                _openAiProfile(
                  openAiApiMode: protocol == 'OpenAI Responses'
                      ? DirectOpenAiApiMode.responses
                      : DirectOpenAiApiMode.chatCompletions,
                ),
                request,
              );
        }

        final events = await run.events.toList();
        await run.done;

        expect(http.requests, isEmpty);
        expect(events.whereType<DirectStreamDone>(), isEmpty);
        expect(
          events.whereType<DirectStreamError>().single.message,
          'The direct request has no serializable messages.',
        );
      },
    );
  }

  for (final protocol in const ['OpenAI Chat', 'OpenAI Responses', 'Ollama']) {
    test('$protocol rejects tool parameters before network dispatch', () async {
      final http = _QueuedAdapter(const <_Reply>[]);
      final request = DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        parameters: const {
          'tools': [
            {
              'type': 'function',
              'function': {'name': 'dangerous_tool'},
            },
          ],
          'tool_choice': 'auto',
        },
      );

      final run = protocol == 'Ollama'
          ? OllamaAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            ).startCompletion(_ollamaProfile(), request)
          : OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            ).startCompletion(
              _openAiProfile(
                openAiApiMode: protocol == 'OpenAI Responses'
                    ? DirectOpenAiApiMode.responses
                    : DirectOpenAiApiMode.chatCompletions,
              ),
              request,
            );

      final events = await run.events.toList();
      await run.done;

      expect(http.requests, isEmpty);
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      expect(
        events.whereType<DirectStreamError>().single.message,
        kDirectToolCallingUnsupportedMessage,
      );
    });
  }

  test('built-in adapters reject unsolicited provider tool calls', () async {
    final openAiHttp = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"choices":[{"delta":{"tool_calls":[{"id":"call-1"}]}}]}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final ollamaHttp = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"tool_calls":[{"function":{"name":"tool"}}]},"done":true}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final responsesHttp = _QueuedAdapter([
      _Reply.json({
        'id': 'resp-tool',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'function_call',
            'call_id': 'call-1',
            'name': 'tool',
            'arguments': '{}',
          },
        ],
      }),
    ]);
    final request = DirectCompletionRequest(
      remoteModelId: 'model',
      messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
    );

    final openAiEvents = await OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(openAiHttp),
      closeClients: false,
    ).startCompletion(_openAiProfile(), request).events.toList();
    final ollamaEvents = await OllamaAdapter(
      dioFactory: (_) => _dio(ollamaHttp),
      closeClients: false,
    ).startCompletion(_ollamaProfile(), request).events.toList();
    final responsesEvents =
        await OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(responsesHttp),
              closeClients: false,
            )
            .startCompletion(
              _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
              request,
            )
            .events
            .toList();

    expect(
      openAiEvents.whereType<DirectStreamError>().single.message,
      kDirectToolCallingUnsupportedMessage,
    );
    expect(
      ollamaEvents.whereType<DirectStreamError>().single.message,
      kDirectToolCallingUnsupportedMessage,
    );
    expect(
      responsesEvents.whereType<DirectStreamError>().single.message,
      kDirectToolCallingUnsupportedMessage,
    );
  });

  test(
    'OpenAI Responses rejects every SDK tool output item even beside text',
    () async {
      const toolOutputTypes = <String>[
        'function_call',
        'web_search_call',
        'file_search_call',
        'code_interpreter_call',
        'image_generation_call',
        'local_shell_call',
        'local_shell_call_output',
        'shell_call',
        'shell_call_output',
        'mcp_call',
        'tool_search_call',
        'tool_search_output',
        'computer_call',
        'custom_tool_call',
        'custom_tool_call_output',
        'additional_tools',
      ];
      final request = DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      );

      for (final toolType in toolOutputTypes) {
        final http = _QueuedAdapter([
          _Reply.json({
            'id': 'resp-$toolType',
            'object': 'response',
            'created_at': 1,
            'status': 'completed',
            'output': [
              {
                'type': 'message',
                'id': 'msg-$toolType',
                'role': 'assistant',
                'status': 'completed',
                'content': [
                  {'type': 'output_text', 'text': 'must not be accepted'},
                ],
              },
              {'type': toolType},
            ],
          }),
        ]);

        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                  request,
                )
                .events
                .toList();

        expect(
          events.whereType<DirectStreamError>().single.message,
          kDirectToolCallingUnsupportedMessage,
          reason: toolType,
        );
        expect(
          events.whereType<DirectContentDelta>(),
          isEmpty,
          reason: toolType,
        );
        expect(events.whereType<DirectStreamDone>(), isEmpty, reason: toolType);
      }
    },
  );

  test(
    'OpenAI Responses settles immediately when terminal SSE has no EOF',
    () async {
      final completed = {
        'type': 'response.completed',
        'response': {
          'id': 'resp_terminal_open_stream',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'id': 'msg_terminal_open_stream',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'terminal answer'},
              ],
            },
          ],
        },
      };
      final http = _NeverEndingStreamAdapter(
        utf8.encode('data: ${jsonEncode(completed)}\n\n'),
        contentType: 'text/event-stream',
      );
      final run =
          OpenAiCompatibleAdapter(
            dioFactory: (_) => _dio(http),
            closeClients: false,
            streamIdleTimeout: const Duration(seconds: 30),
            streamMaxDuration: const Duration(minutes: 1),
          ).startCompletion(
            _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          );

      final events = await run.events.toList().timeout(
        const Duration(seconds: 1),
      );
      await run.done.timeout(const Duration(seconds: 1));
      await http.sourceCancelled.future.timeout(const Duration(seconds: 1));

      expect(
        events.whereType<DirectContentDelta>().single.content,
        'terminal answer',
      );
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'successful terminal drain is time-bounded despite heartbeats',
    () async {
      final http = _HeartbeatAdapter(
        utf8.encode(
          'data: {"choices":[{"delta":{"content":"ok"}}]}\n\n'
          'data: [DONE]\n\n',
        ),
        contentType: 'text/event-stream',
      );
      final run =
          OpenAiCompatibleAdapter(
            dioFactory: (_) => _dio(http),
            closeClients: false,
            streamIdleTimeout: const Duration(seconds: 30),
            streamMaxDuration: const Duration(minutes: 1),
            successDrainTimeout: const Duration(milliseconds: 25),
            maxSuccessDrainBytes: 64 * 1024 * 1024,
          ).startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          );

      final events = await run.events.toList().timeout(
        const Duration(seconds: 1),
      );
      await run.done.timeout(const Duration(seconds: 1));

      expect(events.whereType<DirectContentDelta>().single.content, 'ok');
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(http.sourceCancelled, isTrue);
    },
  );

  for (final adapterName in const ['OpenAI', 'Ollama']) {
    test('$adapterName model discovery never logs a foreign stack', () async {
      const apiKey = 'direct-log-api-secret';
      const headerSecret = 'direct-log-header-secret';
      const stackSecret = 'direct-log-foreign-stack-secret';
      final http = _ForeignStackAdapter(
        error: 'foreign model error $apiKey $headerSecret',
        stackTrace: StackTrace.fromString('$stackSecret $apiKey $headerSecret'),
      );
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (value, {wrapWidth}) {
        if (value != null) logs.add(value);
      };

      try {
        if (adapterName == 'OpenAI') {
          await expectLater(
            OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            ).listModels(
              _openAiProfile(
                apiKey: apiKey,
                customHeaders: const {'X-Private': headerSecret},
              ),
            ),
            throwsA(isA<DirectProviderException>()),
          );
        } else {
          await expectLater(
            OllamaAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            ).listModels(
              _ollamaProfile(
                apiKey: apiKey,
                customHeaders: const {'X-Private': headerSecret},
              ),
            ),
            throwsA(isA<DirectProviderException>()),
          );
        }
      } finally {
        debugPrint = previousDebugPrint;
      }

      final combined = logs.join('\n');
      expect(combined, contains('models-failed'));
      expect(combined, isNot(contains(apiKey)));
      expect(combined, isNot(contains(headerSecret)));
      expect(combined, isNot(contains(stackSecret)));
      expect(combined, isNot(contains('foreign model error')));
    });

    test('$adapterName completion never logs a foreign stack', () async {
      const apiKey = 'direct-completion-log-api-secret';
      const headerSecret = 'direct-completion-log-header-secret';
      const stackSecret = 'direct-completion-foreign-stack-secret';
      final http = _ForeignStackAdapter(
        error: 'foreign completion error $apiKey $headerSecret',
        stackTrace: StackTrace.fromString('$stackSecret $apiKey $headerSecret'),
      );
      final logs = <String>[];
      final previousDebugPrint = debugPrint;
      debugPrint = (value, {wrapWidth}) {
        if (value != null) logs.add(value);
      };

      try {
        final request = DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        );
        final run = adapterName == 'OpenAI'
            ? OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              ).startCompletion(
                _openAiProfile(
                  apiKey: apiKey,
                  customHeaders: const {'X-Private': headerSecret},
                ),
                request,
              )
            : OllamaAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              ).startCompletion(
                _ollamaProfile(
                  apiKey: apiKey,
                  customHeaders: const {'X-Private': headerSecret},
                ),
                request,
              );
        final events = await run.events.toList();
        await run.done;
        expect(events.whereType<DirectStreamError>(), hasLength(1));
      } finally {
        debugPrint = previousDebugPrint;
      }

      final combined = logs.join('\n');
      expect(combined, contains('completion-failed'));
      expect(combined, isNot(contains(apiKey)));
      expect(combined, isNot(contains(headerSecret)));
      expect(combined, isNot(contains(stackSecret)));
      expect(combined, isNot(contains('foreign completion error')));
    });
  }

  test(
    'OpenAI adapter discovers models at the exact configured API root',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'object': 'list',
          'data': [
            {'id': 'gpt-test', 'name': 'GPT Test'},
            {'id': 'gpt-test'},
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final models = await adapter.listModels(_openAiProfile());

      expect(models, hasLength(1));
      expect(models.single.id, 'gpt-test');
      expect(models.single.isMultimodal, isTrue);
      expect(http.requests.single.uri.toString(), 'https://api.test/v1/models');
      expect(http.requests.single.followRedirects, isFalse);
      expect(http.requests.single.headers['Authorization'], 'Bearer secret');
    },
  );

  test(
    'OpenRouter probe validates the key and lists user-filtered models',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'data': {'label': 'Conduit key', 'limit_remaining': 10},
        }),
        _Reply.json({
          'data': [
            {
              'id': 'anthropic/claude-sonnet-4',
              'name': 'Claude Sonnet 4',
              'architecture': {
                'input_modalities': ['text', 'image', 'file'],
              },
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final result = await adapter.probe(
        _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
      );

      expect(result.reachable, isTrue);
      expect(result.modelCount, 1);
      expect(http.requests.map((request) => request.uri.toString()), [
        'https://openrouter.ai/api/v1/key',
        'https://openrouter.ai/api/v1/models/user',
      ]);
      expect(
        http.requests.every(
          (request) => request.headers['Authorization'] == 'Bearer secret',
        ),
        isTrue,
      );
    },
  );

  test(
    'OpenRouter discovery derives image generation from output modalities',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'data': [
            {
              'id': 'image-model',
              'architecture': {
                'input_modalities': ['text'],
                'output_modalities': ['text', 'IMAGE'],
              },
            },
            {
              'id': 'text-model',
              'architecture': {
                'input_modalities': ['text'],
                'output_modalities': ['text'],
              },
            },
            {'id': 'unknown-model'},
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final models = await adapter.listModels(
        _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
      );
      DirectRemoteModel model(String id) =>
          models.firstWhere((candidate) => candidate.id == id);

      expect(model('image-model').capabilities['image_generation'], isTrue);
      expect(model('text-model').capabilities['image_generation'], isFalse);
      expect(model('unknown-model').capabilities['image_generation'], isFalse);
      expect(
        http.requests.single.uri.toString(),
        'https://openrouter.ai/api/v1/models/user',
      );
    },
  );

  test('OpenRouter discovery drops Batch API-only model variants', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'data': [
          {'id': 'anthropic/claude-sonnet-4:batch'},
          {'id': 'anthropic/claude-sonnet-4'},
          {'id': 'x:free'},
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(
      _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
    );

    expect(models.map((model) => model.id), [
      'anthropic/claude-sonnet-4',
      'x:free',
    ]);
    expect(
      http.requests.single.uri.toString(),
      'https://openrouter.ai/api/v1/models/user',
    );
  });

  test('non-OpenRouter discovery keeps batch-suffixed model ids', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'data': [
          {'id': 'custom-model:batch'},
          {'id': 'custom-model'},
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(_openAiProfile());

    expect(models.map((model) => model.id), [
      'custom-model:batch',
      'custom-model',
    ]);
  });

  test('OpenRouter discovery normalizes model reasoning metadata', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'data': [
          {
            'id': 'limited',
            'reasoning': {
              'supported_efforts': [
                'high',
                'minimal',
                'none',
                'future',
                'high',
              ],
              'default_effort': 'minimal',
              'default_enabled': true,
              'supports_max_tokens': false,
              'mandatory': true,
            },
          },
          {
            'id': 'all-efforts',
            'reasoning': {'supported_efforts': null},
          },
          {'id': 'not-reasoning'},
          {
            'id': 'malformed',
            'reasoning': {'supported_efforts': 'high'},
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(
      _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
    );
    DirectRemoteModel model(String id) =>
        models.firstWhere((candidate) => candidate.id == id);

    check(model('limited').capabilities['reasoning']).isA<Map>().deepEquals({
      'supported_efforts': ['high', 'minimal', 'none'],
      'default_effort': 'minimal',
      'default_enabled': true,
      'supports_max_tokens': false,
      'mandatory': true,
    });
    check(model('all-efforts').capabilities['reasoning'])
        .isA<Map>()
        .deepEquals({'supported_efforts': null, 'mandatory': false});
    check(model('not-reasoning').capabilities.containsKey('reasoning'))
        .isFalse();
    check(model('malformed').capabilities.containsKey('reasoning')).isFalse();
  });

  for (final mode in DirectOpenAiApiMode.values) {
    test(
      'OpenRouter ${mode.storageValue} uses unified reasoning effort',
      () async {
        final http = _QueuedAdapter([
          mode == DirectOpenAiApiMode.responses
              ? _Reply.json({
                  'id': 'resp_1',
                  'object': 'response',
                  'created_at': 1,
                  'status': 'completed',
                  'output': <Object>[],
                })
              : _Reply.json({
                  'choices': [
                    {
                      'message': {'content': 'ok'},
                    },
                  ],
                }),
        ]);
        final adapter = OpenAiCompatibleAdapter(
          dioFactory: (_) => _dio(http),
          closeClients: false,
        );

        final run = adapter.startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl, openAiApiMode: mode),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            parameters: const {'reasoning_effort': 'HIGH'},
          ),
        );
        await run.events.toList();
        await run.done;

        final body = http.requests.single.data as Map;
        check(body.containsKey('reasoning_effort')).isFalse();
        check(body['reasoning']).isA<Map>().deepEquals({'effort': 'high'});
      },
    );
  }

  test(
    'non-OpenRouter connections retain reasoning_effort shorthand',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final run = adapter.startCompletion(
        _openAiProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          parameters: const {'reasoning_effort': 'custom-provider-value'},
        ),
      );
      await run.events.toList();
      await run.done;

      final body = http.requests.single.data as Map;
      check(body['reasoning_effort']).equals('custom-provider-value');
      check(body.containsKey('reasoning')).isFalse();
    },
  );

  for (final (:label, :baseUrl, :withTools, :effort) in [
    (
      label: 'OpenAI without tools',
      baseUrl: 'https://api.openai.com/v1',
      withTools: false,
      effort: 'high',
    ),
    (
      label: 'OpenAI with tools and effort none',
      baseUrl: 'https://api.openai.com/v1',
      withTools: true,
      effort: 'none',
    ),
    (
      label: 'OpenAI with tools and no effort',
      baseUrl: 'https://api.openai.com/v1',
      withTools: true,
      effort: null,
    ),
    (
      label: 'a compatible server with tools',
      baseUrl: 'https://api.test/v1',
      withTools: true,
      effort: 'high',
    ),
  ]) {
    test('Chat Completions keeps the turn: $label', () async {
      final http = _QueuedAdapter([_Reply.json(_chatAnswerPayload('ok'))]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final run = adapter.startCompletion(
        _openAiProfile(baseUrl: baseUrl),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          tools: withTools ? _localToolRuntime() : null,
          parameters: {'reasoning_effort': ?effort},
        ),
      );
      final events = await run.events.toList();
      await run.done;

      check(events.whereType<DirectStreamError>()).isEmpty();
      check(http.requests.single.path).equals('chat/completions');
      final body = http.requests.single.data as Map;
      check(body.containsKey('messages')).isTrue();
      check(body.containsKey('tools')).equals(withTools);
      check(body['reasoning_effort']).equals(effort);
      check(body.containsKey('reasoning')).isFalse();
      check(body.containsKey('store')).isFalse();
    });
  }

  test(
    'an OpenAI Chat Completions tool turn with an effort goes over Responses',
    () async {
      final http = _QueuedAdapter([
        _Reply.json(
          _responsesPayload(
            id: 'resp_routed',
            output: [_responsesMessage('msg-routed', 'ok')],
          ),
        ),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final run = adapter.startCompletion(
        _openAiProfile(baseUrl: 'https://api.openai.com/v1'),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          tools: _localToolRuntime(),
          parameters: const {'reasoning_effort': 'high'},
        ),
      );
      final events = await run.events.toList();
      await run.done;

      check(events.whereType<DirectStreamError>()).isEmpty();
      check(
        events.whereType<DirectContentDelta>().map((event) => event.content),
      ).deepEquals(['ok']);
      check(http.requests.single.path).equals('responses');
      final body = http.requests.single.data as Map;
      check(body['store']).equals(false);
      check(body['include'])
          .isA<List>()
          .deepEquals(['reasoning.encrypted_content']);
      check(body.containsKey('reasoning_effort')).isFalse();
      check(body['reasoning']).isA<Map>().deepEquals({'effort': 'high'});
      check(body.containsKey('messages')).isFalse();
      check(body['input']).isA<List>().length.equals(1);
      check(body['parallel_tool_calls']).equals(false);
      final tool = (body['tools'] as List).single as Map;
      check(tool['type']).equals('function');
      check(tool['name']).equals('mcp_deadbeef_weather');
      check(tool['parameters']).isA<Map>().deepEquals({
        'type': 'object',
        'properties': {
          'city': {'type': 'string'},
        },
      });
      check(tool.containsKey('function')).isFalse();
    },
  );

  for (final apiMode in DirectOpenAiApiMode.values) {
    test(
      'an OpenAI ${apiMode.storageValue} tool loop replays encrypted reasoning '
      'without storage',
      () async {
        final reasoning = <String, dynamic>{
          'type': 'reasoning',
          'id': 'rs-1',
          'summary': [
            {'type': 'summary_text', 'text': 'Need weather.'},
          ],
          'encrypted_content': 'opaque-reasoning',
        };
        final http = _QueuedAdapter([
          _responsesStream([
            {
              'type': 'response.reasoning_summary_text.delta',
              'output_index': 0,
              'summary_index': 0,
              'delta': 'Need weather.',
            },
            _responsesCompleted(
              _responsesPayload(
                id: 'resp-tool',
                output: [
                  reasoning,
                  _responsesFunctionCall(id: 'fc-1', callId: 'call-1'),
                ],
              ),
            ),
          ]),
          _responsesStream([
            {
              'type': 'response.output_text.delta',
              'output_index': 0,
              'content_index': 0,
              'delta': 'It is sunny.',
            },
            _responsesCompleted(
              _responsesPayload(
                id: 'resp-final',
                output: [_responsesMessage('msg-final', 'It is sunny.')],
              ),
            ),
          ]),
        ]);

        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(
                    baseUrl: 'https://api.openai.com/v1',
                    openAiApiMode: apiMode,
                  ),
                  DirectCompletionRequest(
                    remoteModelId: 'model',
                    messages: [
                      DirectChatMessage.text(role: 'user', text: 'weather'),
                    ],
                    tools: _localToolRuntime(
                      decision: DirectToolApprovalDecision.allowAlways,
                      requiresUserDecision: false,
                    ),
                    parameters: const {'reasoning_effort': 'medium'},
                  ),
                )
                .events
                .toList();

        check(events.whereType<DirectStreamError>()).isEmpty();
        check(events.whereType<DirectReasoningDelta>().single.content)
            .equals('Need weather.');
        check(events.whereType<DirectToolCallCompleted>()).length.equals(1);
        check(
          events.whereType<DirectContentDelta>().map((event) => event.content),
        ).deepEquals(['It is sunny.']);
        check(events.whereType<DirectStreamDone>()).length.equals(1);

        check(http.requests).length.equals(2);
        for (final request in http.requests) {
          check(request.path).equals('responses');
          final body = request.data as Map;
          check(body['store']).equals(false);
          check(body['include'])
              .isA<List>()
              .deepEquals(['reasoning.encrypted_content']);
          check(body['reasoning']).isA<Map>().deepEquals({'effort': 'medium'});
        }
        final replay = (http.requests.last.data as Map)['input'] as List;
        check(replay.map((item) => (item as Map)['type'])).deepEquals([
          'message',
          'reasoning',
          'function_call',
          'function_call_output',
        ]);
        check((replay[1] as Map)['encrypted_content'])
            .equals('opaque-reasoning');
      },
    );
  }

  test('an OpenAI conversation can switch protocol between turns', () async {
    final http = _QueuedAdapter([
      _Reply.json(_chatAnswerPayload('Hi there.')),
      _Reply.json(
        _responsesPayload(
          id: 'resp-switch',
          output: [_responsesMessage('msg-switch', 'Sunny.')],
        ),
      ),
      _Reply.json(_chatAnswerPayload('You are welcome.')),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _openAiProfile(baseUrl: 'https://api.openai.com/v1');
    final history = <DirectChatMessage>[
      DirectChatMessage.text(role: 'user', text: 'hello'),
    ];

    Future<String> turn({required bool withTools}) async {
      final events = await adapter
          .startCompletion(
            profile,
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: List.of(history),
              tools: withTools ? _localToolRuntime() : null,
              parameters: const {'reasoning_effort': 'high'},
            ),
          )
          .events
          .toList();
      check(events.whereType<DirectStreamError>()).isEmpty();
      return events
          .whereType<DirectContentDelta>()
          .map((event) => event.content)
          .join();
    }

    history.add(
      DirectChatMessage.text(
        role: 'assistant',
        text: await turn(withTools: false),
      ),
    );
    history.add(DirectChatMessage.text(role: 'user', text: 'weather?'));
    history.add(
      DirectChatMessage.text(
        role: 'assistant',
        text: await turn(withTools: true),
      ),
    );
    history.add(DirectChatMessage.text(role: 'user', text: 'thanks'));
    check(await turn(withTools: false)).equals('You are welcome.');

    check(http.requests.map((request) => request.path))
        .deepEquals(['chat/completions', 'responses', 'chat/completions']);
    final routed = http.requests[1].data as Map;
    check(routed['store']).equals(false);
    final input = (routed['input'] as List).cast<Map>();
    check(input.map((item) => item['role']))
        .deepEquals(['user', 'assistant', 'user']);
    check(input.any((item) => item.containsKey('id'))).isFalse();
    check(((input[1]['content'] as List).single as Map)['text'])
        .equals('Hi there.');
    final after = http.requests[2].data as Map;
    check(after['reasoning_effort']).equals('high');
    final messages = (after['messages'] as List).cast<Map>();
    check(messages.map((message) => message['role']))
        .deepEquals(['user', 'assistant', 'user', 'assistant', 'user']);
    check(messages[3]['content']).equals('Sunny.');
  });

  for (final withTools in [false, true]) {
    final tools = withTools ? 'beside tools' : 'without tools';
    test('OpenAI Responses mode sends reasoning.effort $tools', () async {
      final http = _QueuedAdapter([
        _Reply.json(
          _responsesPayload(
            id: 'resp_effort',
            output: [_responsesMessage('msg-effort', 'ok')],
          ),
        ),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final run = adapter.startCompletion(
        _openAiProfile(
          baseUrl: 'https://api.openai.com/v1',
          openAiApiMode: DirectOpenAiApiMode.responses,
        ),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          tools: withTools ? _localToolRuntime() : null,
          parameters: const {'reasoning_effort': 'high'},
        ),
      );
      final events = await run.events.toList();
      await run.done;

      check(events.whereType<DirectStreamError>()).isEmpty();
      check(http.requests.single.path).equals('responses');
      final body = http.requests.single.data as Map;
      check(body.containsKey('tools')).equals(withTools);
      check(body.containsKey('reasoning_effort')).isFalse();
      check(body['reasoning']).isA<Map>().deepEquals({'effort': 'high'});
      check(body['store']).equals(false);
      check(body['include'])
          .isA<List>()
          .deepEquals(['reasoning.encrypted_content']);
    });
  }

  test('a compatible Responses server gets no storage fields', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp_compatible',
          output: [_responsesMessage('msg-compatible', 'ok')],
        ),
      ),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final run = adapter.startCompletion(
      _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        tools: _localToolRuntime(),
      ),
    );
    await run.events.toList();
    await run.done;

    final body = http.requests.single.data as Map;
    check(body.containsKey('store')).isFalse();
    check(body.containsKey('include')).isFalse();
  });

  test(
    'OpenRouter automatic reasoning omits every reasoning override',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final run = adapter.startCompletion(
        _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          parameters: const {
            'reasoning_effort': 'automatic',
            'reasoning': {'effort': 'high'},
          },
        ),
      );
      await run.events.toList();
      await run.done;

      final body = http.requests.single.data as Map;
      check(body.containsKey('reasoning_effort')).isFalse();
      check(body.containsKey('reasoning')).isFalse();
    },
  );

  test(
    'OpenRouter rejects malformed nested reasoning before dispatch',
    () async {
      final http = _QueuedAdapter(const []);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
              parameters: const {'reasoning': 'invalid'},
            ),
          )
          .events
          .toList();

      check(http.requests).isEmpty();
      check(events.whereType<DirectStreamError>().single.message)
          .equals('OpenRouter reasoning configuration is invalid.');
    },
  );

  test(
    'OpenRouter compiles web and PDF features and emits extensions',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {
                'content': 'Grounded answer.',
                'annotations': [
                  {
                    'type': 'url_citation',
                    'url_citation': {
                      'url': 'https://example.com/source',
                      'title': 'Example source',
                      'content': 'Relevant excerpt',
                    },
                  },
                  {
                    'type': 'file',
                    'file': {
                      'hash': 'pdf-hash',
                      'name': 'brief.pdf',
                      'content': [
                        {'type': 'text', 'text': 'Parsed PDF'},
                      ],
                    },
                  },
                ],
              },
            },
          ],
          'usage': {
            'total_tokens': 7,
            'cost': 0.0123,
            'server_tool_use': {'web_search_requests': 1},
          },
          'openrouter_metadata': {
            'strategy': 'fallback',
            'attempt': 2,
            'pipeline': [
              {'type': 'server_tools', 'name': 'server-tools'},
            ],
          },
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final pdf = base64Encode(utf8.encode('%PDF-1.4'));

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'anthropic/claude-sonnet-4',
              enableWebSearch: true,
              messages: [
                DirectChatMessage(
                  role: 'user',
                  parts: [
                    const DirectTextPart('Use this PDF'),
                    DirectFilePart(
                      filename: 'brief.pdf',
                      dataUrl: 'data:application/pdf;base64,$pdf',
                    ),
                  ],
                ),
              ],
            ),
          )
          .events
          .toList();

      final request = http.requests.single;
      expect(
        request.uri.toString(),
        'https://openrouter.ai/api/v1/chat/completions',
      );
      expect(request.headers['X-OpenRouter-Metadata'], 'enabled');
      final body = request.data as Map;
      expect(body['stream'], isTrue);
      expect(request.headers['Accept'], 'text/event-stream');
      expect(body['max_tool_calls'], 4);
      final tools = body['tools'] as List;
      expect(tools.map((tool) => (tool as Map)['type']), [
        'openrouter:web_search',
      ]);
      final plugins = body['plugins'] as List;
      expect(
        plugins.map((plugin) => (plugin as Map)['id']),
        containsAll(['file-parser', 'context-compression']),
      );
      final parser = plugins.cast<Map>().firstWhere(
        (plugin) => plugin['id'] == 'file-parser',
      );
      expect((parser['pdf'] as Map)['engine'], 'cloudflare-ai');
      final messages = body['messages'] as List;
      final content = (messages.single as Map)['content'] as List;
      expect(
        content.map((part) => (part as Map)['type']),
        containsAll(['text', 'file']),
      );
      expect(
        events.whereType<DirectSourceFound>().single.url,
        'https://example.com/source',
      );
      expect(
        events.whereType<DirectContentDelta>().single.content,
        'Grounded answer.',
      );
      expect(
        events
            .whereType<DirectFileAnnotationsUpdate>()
            .single
            .annotations
            .single['type'],
        'file',
      );
      expect(
        events
            .whereType<DirectProviderMetadataUpdate>()
            .single
            .metadata['attempt'],
        2,
      );
      expect(
        events.whereType<DirectUsageUpdate>().single.usage['cost'],
        0.0123,
      );
    },
  );

  test('OpenRouter uses the dedicated Image API and emits an asset', () async {
    const image = 'data:image/png;base64,AQID';
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'content': 'A luminous fox beneath an aurora',
            },
          },
        ],
        'usage': {'total_tokens': 5, 'cost': 0.001},
      }),
      _Reply.json({
        'data': [
          {'b64_json': 'AQID', 'media_type': 'image/png'},
        ],
        'usage': {'total_tokens': 4000, 'cost': 0.04},
      }),
      _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'Here is the image.'},
          },
        ],
        'usage': {'total_tokens': 4, 'cost': 0.002},
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'anthropic/claude-sonnet-4',
            enableWebSearch: true,
            enableImageGeneration: true,
            imageGenerationModel: 'google/gemini-3.1-flash-image',
            messages: [
              DirectChatMessage.text(
                role: 'user',
                text: 'Create a fox beneath an aurora',
              ),
            ],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(http.requests, hasLength(3));
    expect(http.requests.map((request) => request.uri.path), <String>[
      '/api/v1/chat/completions',
      '/api/v1/images',
      '/api/v1/chat/completions',
    ]);
    final refinementRequest = http.requests.first.data as Map;
    expect(
      ((refinementRequest['tools'] as List).single as Map)['type'],
      'openrouter:web_search',
    );
    final imageRequest = http.requests[1].data as Map;
    expect(imageRequest['model'], 'google/gemini-3.1-flash-image');
    expect(imageRequest['prompt'], 'A luminous fox beneath an aurora');
    expect(imageRequest['n'], 1);
    final generated = events.whereType<DirectGeneratedImage>().single;
    expect(generated.dataUrl, image);
    expect(generated.mediaType, 'image/png');
    expect(
      events.whereType<DirectContentDelta>().single.content,
      'Here is the image.',
    );
    expect(
      events.whereType<DirectUsageUpdate>().last.usage['cost'],
      closeTo(0.043, 0.000001),
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenRouter Image API supports a Responses-mode parent', () async {
    Map<String, dynamic> response(String id, String text) => <String, dynamic>{
      'id': id,
      'object': 'response',
      'created_at': 1,
      'status': 'completed',
      'output': <Map<String, dynamic>>[
        <String, dynamic>{
          'type': 'message',
          'id': 'message-$id',
          'role': 'assistant',
          'status': 'completed',
          'content': <Map<String, dynamic>>[
            <String, dynamic>{'type': 'output_text', 'text': text},
          ],
        },
      ],
    };

    final http = _QueuedAdapter([
      _Reply.json(response('refinement', 'A refined image prompt')),
      _Reply.json({
        'data': [
          {'b64_json': 'AQID', 'media_type': 'image/png'},
        ],
      }),
      _Reply.json(response('acknowledgement', 'Image generated.')),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(
            baseUrl: kOpenRouterApiBaseUrl,
            openAiApiMode: DirectOpenAiApiMode.responses,
          ),
          DirectCompletionRequest(
            remoteModelId: 'openai/gpt-5-mini',
            enableImageGeneration: true,
            messages: [
              DirectChatMessage.text(role: 'user', text: 'Create an image'),
            ],
          ),
        )
        .events
        .toList();

    expect(http.requests.map((request) => request.uri.path), <String>[
      '/api/v1/responses',
      '/api/v1/images',
      '/api/v1/responses',
    ]);
    final refinement = http.requests.first.data as Map;
    expect(refinement['input'], 'Create an image');
    expect(refinement['instructions'], isA<String>());
    expect((http.requests[1].data as Map)['model'], 'openai/gpt-5-image');
    expect(events.whereType<DirectGeneratedImage>(), hasLength(1));
    expect(
      events.whereType<DirectContentDelta>().single.content,
      'Image generated.',
    );
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenRouter does not accept unsolicited chat images', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'content': null,
              'images': [
                {
                  'image_url': {'url': 'data:image/png;base64,AQID'},
                },
              ],
            },
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'openai/gpt-5-mini',
            messages: [DirectChatMessage.text(role: 'user', text: 'Hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectGeneratedImage>(), isEmpty);
    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'The provider returned an invalid response.',
    );
  });

  test(
    'OpenRouter skips malformed Image API entries before a valid image',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'A refined prompt'},
            },
          ],
        }),
        _Reply.json({
          'data': [
            null,
            {'b64_json': 'AQID', 'media_type': 'image/png'},
          ],
        }),
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'Image generated.'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'openai/gpt-5-mini',
              enableImageGeneration: true,
              messages: [
                DirectChatMessage.text(role: 'user', text: 'Create an image'),
              ],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectGeneratedImage>(), hasLength(1));
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('OpenRouter rejects unpadded Image API base64', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'A refined prompt'},
          },
        ],
      }),
      _Reply.json({
        'data': [
          {'b64_json': 'AQI', 'media_type': 'image/png'},
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'openai/gpt-5-mini',
            enableImageGeneration: true,
            messages: [
              DirectChatMessage.text(role: 'user', text: 'Create an image'),
            ],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectGeneratedImage>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'The provider returned an invalid response.',
    );
  });

  test(
    'OpenRouter accounts generated images outside the text budget',
    () async {
      const base64 =
          'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'P'},
            },
          ],
        }),
        _Reply.json({
          'data': [
            {'b64_json': base64, 'media_type': 'image/png'},
          ],
        }),
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'Done.'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        maxStreamCharacters: 16,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'openai/gpt-5-mini',
              enableImageGeneration: true,
              messages: [
                DirectChatMessage.text(role: 'user', text: 'Create an image'),
              ],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(
        events.whereType<DirectGeneratedImage>().single.dataUrl,
        'data:image/png;base64,$base64',
      );
      expect(events.whereType<DirectContentDelta>().single.content, 'Done.');
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'OpenRouter preserves a generated image when parent continuation fails',
    () async {
      const image = 'data:image/png;base64,AQID';
      final http = _QueuedAdapter([
        _Reply.json({
          'error': {'message': 'Refinement unavailable'},
        }, statusCode: 503),
        _Reply.json({
          'data': [
            {'b64_json': 'AQID', 'media_type': 'image/png'},
          ],
        }),
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': null},
              'error': {
                'code': 400,
                'message': 'Parent continuation failed',
                'metadata': {'error_type': 'invalid_request'},
              },
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'google/gemini-3.5-flash-lite',
              enableImageGeneration: true,
              imageGenerationModel: 'google/gemini-3.1-flash-image',
              messages: [
                DirectChatMessage.text(role: 'user', text: 'Create an image'),
              ],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect((http.requests[1].data as Map)['prompt'], 'Create an image');
      expect(events.whereType<DirectGeneratedImage>().single.dataUrl, image);
      expect(events.whereType<DirectContentDelta>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('OpenRouter surfaces dedicated image generation errors', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'Create an image'},
          },
        ],
      }),
      _Reply.json({
        'error': {
          'code': 502,
          'message': 'Image generation failed',
          'metadata': {'error_type': 'provider_unavailable'},
        },
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'anthropic/claude-sonnet-4',
            enableImageGeneration: true,
            messages: [
              DirectChatMessage.text(role: 'user', text: 'Create an image'),
            ],
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectStreamError>().single.message,
      'Image generation failed',
    );
    expect(events.whereType<DirectGeneratedImage>(), isEmpty);
    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenRouter rejects malformed PDF base64 before dispatch', () async {
    final http = _QueuedAdapter(const []);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [
              DirectChatMessage(
                role: 'user',
                parts: const [
                  DirectFilePart(
                    filename: 'brief.pdf',
                    dataUrl: 'data:application/pdf;base64,JVBERi0=xLjQ',
                  ),
                ],
              ),
            ],
          ),
        )
        .events
        .toList();

    expect(http.requests, isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'The PDF attachment is invalid.',
    );
  });

  test('OpenRouter rejects PDF filenames with trailing controls', () async {
    final http = _QueuedAdapter(const []);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final pdf = base64Encode(utf8.encode('%PDF-1.4'));

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [
              DirectChatMessage(
                role: 'user',
                parts: [
                  DirectFilePart(
                    filename: 'brief.pdf\n',
                    dataUrl: 'data:application/pdf;base64,$pdf',
                  ),
                ],
              ),
            ],
          ),
        )
        .events
        .toList();

    check(http.requests).isEmpty();
    check(events.whereType<DirectStreamError>().single.message)
        .equals('The PDF attachment is invalid.');
  });

  test('OpenRouter deduplicates cumulative streamed extensions', () async {
    const annotations = [
      {
        'type': 'url_citation',
        'url_citation': {
          'url': 'https://example.com/source',
          'title': 'Example source',
        },
      },
      {
        'type': 'file',
        'file': {
          'hash': 'pdf-hash',
          'name': 'brief.pdf',
          'content': [
            {'type': 'text', 'text': 'Parsed PDF'},
          ],
        },
      },
    ];
    final first = jsonEncode({
      'choices': [
        {
          'delta': {'content': 'Grounded ', 'annotations': annotations},
        },
      ],
    });
    final second = jsonEncode({
      'choices': [
        {
          'delta': {'content': 'answer.', 'annotations': annotations},
        },
      ],
    });
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('data: $first\n\ndata: $second\n\ndata: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events
          .whereType<DirectContentDelta>()
          .map((event) => event.content)
          .join(),
      'Grounded answer.',
    );
    expect(events.whereType<DirectSourceFound>(), hasLength(1));
    expect(events.whereType<DirectFileAnnotationsUpdate>(), hasLength(1));
    expect((http.requests.single.data as Map)['stream'], isTrue);
    expect(http.requests.single.headers['Accept'], 'text/event-stream');
  });

  test(
    'OpenRouter streams richer citation details for an existing URL',
    () async {
      final first = jsonEncode({
        'choices': [
          {
            'delta': {
              'content': 'Grounded ',
              'annotations': [
                {
                  'type': 'url_citation',
                  'url_citation': {'url': 'https://example.com/source'},
                },
              ],
            },
          },
        ],
      });
      final second = jsonEncode({
        'choices': [
          {
            'delta': {
              'content': 'answer.',
              'annotations': [
                {
                  'type': 'url_citation',
                  'url_citation': {
                    'url': 'https://example.com/source',
                    'title': 'Enriched title',
                    'content': 'Enriched excerpt',
                  },
                },
              ],
            },
          },
        ],
      });
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('data: $first\n\ndata: $second\n\ndata: [DONE]\n\n'),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      final sources = events.whereType<DirectSourceFound>().toList();
      expect(sources, hasLength(2));
      expect(sources.last.title, 'Enriched title');
      expect(sources.last.snippet, 'Enriched excerpt');
    },
  );

  test('non-OpenRouter connections reject managed server tools', () async {
    final http = _QueuedAdapter(const []);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            enableWebSearch: true,
            messages: [DirectChatMessage.text(role: 'user', text: 'search')],
          ),
        )
        .events
        .toList();

    expect(http.requests, isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'This provider does not support Conduit-managed server tools.',
    );
  });

  test('non-OpenRouter connections reject replayed file annotations', () async {
    final http = _QueuedAdapter(const []);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [
              DirectChatMessage(
                role: 'assistant',
                parts: const [DirectTextPart('parsed')],
                annotations: const [
                  {
                    'type': 'file',
                    'file': {
                      'hash': 'hash',
                      'content': [
                        {'type': 'text', 'text': 'parsed'},
                      ],
                    },
                  },
                ],
              ),
            ],
          ),
        )
        .events
        .toList();

    expect(http.requests, isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'Replayed message annotations require an OpenRouter Chat Completions connection.',
    );
  });

  test('non-OpenRouter responses cannot emit OpenRouter extensions', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {
              'content': 'ordinary answer',
              'annotations': [
                {
                  'type': 'url_citation',
                  'url_citation': {'url': 'https://example.com/source'},
                },
                {
                  'type': 'file',
                  'file': {
                    'hash': 'pdf-hash',
                    'content': [
                      {'type': 'text', 'text': 'hidden parsed content'},
                    ],
                  },
                },
              ],
            },
          },
        ],
        'openrouter_metadata': {'attempt': 1},
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectSourceFound>(), isEmpty);
    expect(events.whereType<DirectFileAnnotationsUpdate>(), isEmpty);
    expect(events.whereType<DirectProviderMetadataUpdate>(), isEmpty);
    expect(
      events.whereType<DirectContentDelta>().map((event) => event.content),
      ['ordinary answer'],
    );
  });

  test('malformed OpenRouter metadata does not discard a completion', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {'content': 'valid answer'},
          },
        ],
        'openrouter_metadata': {
          'oversized': List<int>.filled(kMaxDirectUsageContainerEntries + 1, 0),
        },
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(baseUrl: kOpenRouterApiBaseUrl),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectProviderMetadataUpdate>(), isEmpty);
    expect(
      events.whereType<DirectContentDelta>().map((event) => event.content),
      ['valid answer'],
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenRouter Responses capabilities fail before dispatch', () async {
    for (final entry
        in <({DirectCompletionRequest request, String expectedMessage})>[
          (
            request: DirectCompletionRequest(
              remoteModelId: 'model',
              enableWebSearch: true,
              messages: [DirectChatMessage.text(role: 'user', text: 'search')],
            ),
            expectedMessage:
                'OpenRouter web search currently requires Chat Completions.',
          ),
          (
            request: DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [
                DirectChatMessage(
                  role: 'assistant',
                  parts: const [DirectTextPart('parsed')],
                  annotations: const [
                    {
                      'type': 'file',
                      'file': {
                        'hash': 'hash',
                        'content': [
                          {'type': 'text', 'text': 'parsed'},
                        ],
                      },
                    },
                  ],
                ),
              ],
            ),
            expectedMessage:
                'Replayed message annotations require Chat Completions.',
          ),
          (
            request: DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [
                DirectChatMessage(
                  role: 'user',
                  parts: const [
                    DirectFilePart(
                      filename: 'brief.pdf',
                      dataUrl: 'data:application/pdf;base64,JVBERi0=',
                    ),
                  ],
                ),
              ],
            ),
            expectedMessage: 'PDF inputs require Chat Completions.',
          ),
        ]) {
      final http = _QueuedAdapter(const []);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(
              baseUrl: kOpenRouterApiBaseUrl,
              openAiApiMode: DirectOpenAiApiMode.responses,
            ),
            entry.request,
          )
          .events
          .toList();

      expect(http.requests, isEmpty);
      expect(
        events.whereType<DirectStreamError>().single.message,
        entry.expectedMessage,
      );
    }
  });

  test('OpenRouter Responses omits Chat Completions plugins', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'id': 'resp_openrouter',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'id': 'msg_openrouter',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'answer'},
            ],
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(
            baseUrl: kOpenRouterApiBaseUrl,
            openAiApiMode: DirectOpenAiApiMode.responses,
          ),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    final body = http.requests.single.data as Map;
    expect(body, isNot(contains('plugins')));
    expect(body, isNot(contains('tools')));
  });

  test(
    'OpenAI discovery honors advertised image modalities with absent fallback',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'data': [
            {
              'id': 'text-only',
              'architecture': {
                'input_modalities': ['text'],
              },
            },
            {
              'id': 'vision',
              'architecture': {
                'input_modalities': ['text', 'IMAGE'],
              },
            },
            {'id': 'explicit-text', 'is_multimodal': false},
            {
              'id': 'metadata-without-modalities',
              'architecture': {'tokenizer': 'example'},
            },
            {'id': 'metadata-absent'},
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final models = await adapter.listModels(_openAiProfile());
      DirectRemoteModel model(String id) =>
          models.firstWhere((candidate) => candidate.id == id);

      expect(model('text-only').isMultimodal, isFalse);
      expect(model('vision').isMultimodal, isTrue);
      expect(model('explicit-text').isMultimodal, isFalse);
      expect(model('metadata-without-modalities').isMultimodal, isTrue);
      expect(model('metadata-absent').isMultimodal, isTrue);
      expect(model('text-only').capabilities['advertised_multimodal'], isFalse);
      expect(
        model('metadata-absent').capabilities,
        isNot(contains('advertised_multimodal')),
      );
    },
  );

  test('OpenAI adapter normalizes SSE and owns request routing keys', () async {
    final sse = utf8.encode(
      'event: model_load.start\ndata: {"type":"model_load.start"}\n\n'
      'data: {"provider_progress":{"phase":"prompt","fraction":0.5}}\n\n'
      'data: {"choices":[{"delta":{"reasoning_content":"think","content":"Hi 你"}}]}\n\n'
      'data: {"usage":{"total_tokens":3}}\n\n'
      'data: [DONE]\n\n',
    );
    final runeSplit = sse.indexOf(0xE4) + 1;
    final http = _QueuedAdapter([
      _Reply.stream([
        sse.sublist(0, runeSplit),
        sse.sublist(runeSplit),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(),
      DirectCompletionRequest(
        remoteModelId: 'trusted-model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        parameters: const {
          'model': 'forged-model',
          'stream': false,
          'temperature': 0.2,
        },
      ),
    );

    final events = await run.events.toList();
    await run.done;

    expect(events.whereType<DirectProgressUpdate>().map((e) => e.phase), [
      DirectProgressPhase.modelLoad,
      DirectProgressPhase.promptProcessing,
    ]);
    expect(events.whereType<DirectProgressUpdate>().last.fraction, 0.5);
    expect(events.whereType<DirectReasoningDelta>().single.content, 'think');
    expect(events.whereType<DirectContentDelta>().single.content, 'Hi 你');
    expect(
      events.whereType<DirectUsageUpdate>().single.usage['total_tokens'],
      3,
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final request = http.requests.single;
    expect(request.uri.toString(), 'https://api.test/v1/chat/completions');
    expect((request.data as Map)['model'], 'trusted-model');
    expect((request.data as Map)['stream'], isTrue);
    expect((request.data as Map)['temperature'], 0.2);
  });

  test(
    'OpenAI Chat drops image-only non-user history and sends user images',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'content': 'ok'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [
                DirectChatMessage(
                  role: 'system',
                  parts: const [
                    DirectImagePart('data:image/png;base64,c3lzdGVtLW9ubHk='),
                  ],
                ),
                DirectChatMessage(
                  role: 'assistant',
                  parts: const [
                    DirectImagePart(
                      'data:image/png;base64,YXNzaXN0YW50LW9ubHk=',
                    ),
                  ],
                ),
                DirectChatMessage(
                  role: 'system',
                  parts: const [
                    DirectTextPart('instructions'),
                    DirectImagePart('data:image/png;base64,c3lzdGVt'),
                  ],
                ),
                DirectChatMessage(
                  role: 'assistant',
                  parts: const [
                    DirectTextPart('previous answer'),
                    DirectImagePart('data:image/png;base64,YXNzaXN0YW50'),
                  ],
                ),
                DirectChatMessage(
                  role: 'user',
                  parts: const [
                    DirectTextPart('describe'),
                    DirectImagePart('data:image/png;base64,dXNlcg=='),
                  ],
                ),
              ],
            ),
          )
          .events
          .toList();

      final body = http.requests.single.data as Map;
      final messages = body['messages'] as List;
      expect(messages, hasLength(3));
      expect((messages[0] as Map)['content'], 'instructions');
      expect((messages[1] as Map)['content'], 'previous answer');
      final userContent = (messages[2] as Map)['content'] as List;
      expect(
        userContent.whereType<Map>().map((part) => part['type']),
        contains('image_url'),
      );
    },
  );

  test('OpenAI adapter normalizes a non-stream JSON completion', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          jsonEncode({
            'choices': [
              {
                'message': {'content': 'whole answer'},
              },
            ],
            'usage': {'total_tokens': 4},
          }),
        ),
      ], contentType: 'application/json'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(
      events.whereType<DirectContentDelta>().single.content,
      'whole answer',
    );
    expect(
      events.whereType<DirectUsageUpdate>().single.usage['total_tokens'],
      4,
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenAI adapter surfaces a non-stream Chat refusal', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {'refusal': 'I cannot help with that.'},
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectContentDelta>().single.content,
      'I cannot help with that.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'OpenAI adapter rejects JSON without usable completion content',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {'content': ''},
            },
          ],
          'usage': {'total_tokens': 4},
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final run = adapter.startCompletion(
        _openAiProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        ),
      );

      final events = await run.events.toList();

      expect(events.whereType<DirectContentDelta>(), isEmpty);
      expect(
        events.whereType<DirectStreamError>().single.message,
        contains('invalid response'),
      );
      expect(events.whereType<DirectStreamDone>(), isEmpty);
    },
  );

  test('OpenAI adapter rejects whitespace-only completion content', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {'content': ' \n\t '},
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>().single.content, ' \n\t ');
    expect(events.whereType<DirectStreamError>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'OpenAI adapter preserves whitespace before real streamed text',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: {"choices":[{"delta":{"content":"  "}}]}\n\n'
            'data: {"choices":[{"delta":{"content":"answer"}}]}\n\n'
            'data: [DONE]\n\n',
          ),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(
        events.whereType<DirectContentDelta>().map((event) => event.content),
        ['  ', 'answer'],
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('manual model ids bypass both adapter HTTP factories', () async {
    var openAiFactoryCalls = 0;
    var ollamaFactoryCalls = 0;
    final openAi = OpenAiCompatibleAdapter(
      dioFactory: (_) {
        openAiFactoryCalls++;
        return Dio();
      },
    );
    final ollama = OllamaAdapter(
      dioFactory: (_) {
        ollamaFactoryCalls++;
        return Dio();
      },
    );

    final openAiModels = await openAi.listModels(
      _openAiProfile(manualModelIds: const ['manual-a', 'manual-b']),
    );
    final ollamaModels = await ollama.listModels(
      _ollamaProfile(manualModelIds: const ['manual-vision']),
    );

    expect(openAiFactoryCalls, 0);
    expect(ollamaFactoryCalls, 0);
    expect(openAiModels.map((model) => model.id), ['manual-a', 'manual-b']);
    expect(ollamaModels.single.id, 'manual-vision');
    expect(openAiModels.every((model) => model.isMultimodal), isTrue);
    expect(ollamaModels.single.isMultimodal, isTrue);
  });

  test(
    'manual OpenAI probe performs a non-generative liveness request',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream(
          const [],
          contentType: 'application/json',
          statusCode: 405,
        ),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final result = await adapter.probe(
        _openAiProfile(manualModelIds: const ['manual-a', 'manual-b']),
      );

      expect(result.reachable, isTrue);
      expect(result.modelCount, 2);
      expect(http.requests, hasLength(1));
      expect(http.requests.single.method, 'HEAD');
      expect(
        http.requests.single.uri.toString(),
        'https://api.test/v1/chat/completions',
      );
      expect(http.requests.single.data, isNull);
    },
  );

  test('manual OpenAI probe reports authentication failure', () async {
    final http = _QueuedAdapter([
      _Reply.stream(const [], contentType: 'application/json', statusCode: 401),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final result = await adapter.probe(
      _openAiProfile(manualModelIds: const ['manual-a']),
    );

    expect(result.reachable, isFalse);
    expect(result.message, contains('HTTP 401'));
    expect(http.requests, hasLength(1));
  });

  test('manual OpenRouter probe validates the key before liveness', () async {
    final http = _QueuedAdapter([
      _Reply.stream(const [], contentType: 'application/json', statusCode: 401),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final result = await adapter.probe(
      _openAiProfile(
        baseUrl: kOpenRouterApiBaseUrl,
        manualModelIds: const ['manual-a'],
      ),
    );

    expect(result.reachable, isFalse);
    expect(result.message, contains('HTTP 401'));
    expect(http.requests, hasLength(1));
    expect(http.requests.single.method, 'GET');
    expect(
      http.requests.single.uri.toString(),
      'https://openrouter.ai/api/v1/key',
    );
  });

  test('manual Ollama probe uses api/version liveness endpoint', () async {
    final http = _QueuedAdapter([
      _Reply.json({'version': '0.6.0'}),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final result = await adapter.probe(
      _ollamaProfile(manualModelIds: const ['manual-vision']),
    );

    expect(result.reachable, isTrue);
    expect(result.modelCount, 1);
    expect(http.requests, hasLength(1));
    expect(http.requests.single.method, 'GET');
    expect(
      http.requests.single.uri.toString(),
      'http://localhost:11434/api/version',
    );
  });

  test('manual Ollama Cloud probe uses documented api/tags endpoint', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {'name': 'gpt-oss:120b-cloud'},
        ],
      }),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final result = await adapter.probe(
      _ollamaProfile(
        baseUrl: 'https://ollama.com',
        apiKey: 'cloud-key',
        manualModelIds: const ['gpt-oss:120b-cloud'],
      ),
    );

    expect(result.reachable, isTrue);
    expect(result.modelCount, 1);
    expect(http.requests, hasLength(1));
    expect(http.requests.single.method, 'GET');
    expect(http.requests.single.uri.toString(), 'https://ollama.com/api/tags');
  });

  test(
    'manual Ollama probe cannot succeed on an unreachable provider',
    () async {
      final http = _ThrowingAdapter(
        DioException(
          requestOptions: RequestOptions(path: 'api/version'),
          type: DioExceptionType.connectionError,
          message: 'connection refused',
        ),
      );
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final result = await adapter.probe(
        _ollamaProfile(manualModelIds: const ['manual-vision']),
      );

      expect(result.reachable, isFalse);
      expect(result.message, contains('connect'));
      expect(http.requests, hasLength(1));
    },
  );

  test('OpenAI adapter treats SSE EOF without DONE as an error', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('data: {"choices":[{"delta":{"content":"partial"}}]}\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>().single.content, 'partial');
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('completion marker'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter redacts credentials from provider errors', () async {
    const apiKey = 'live-api-key-value';
    const headerSecret = 'private-header-value';
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'error': {'message': 'Authorization: Bearer $apiKey; X-Service-Token: '
                '$headerSecret\u0000\nprovider detail'},
          })}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _openAiProfile(
      apiKey: apiKey,
      customHeaders: const {'X-Service-Token': headerSecret},
    );

    final events = await adapter
        .startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    final message = events.whereType<DirectStreamError>().single.message;
    expect(message, isNot(contains(apiKey)));
    expect(message, isNot(contains(headerSecret)));
    expect(message, isNot(contains('\u0000')));
    expect(message, contains('provider detail'));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter redacts credentials from transport errors', () async {
    const apiKey = 'transport-api-key-value';
    const headerSecret = 'transport-header-value';
    final http = _ThrowingAdapter(
      StateError(
        'Authorization: Bearer $apiKey; '
        'X-Service-Token: $headerSecret',
      ),
    );
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(
        apiKey: apiKey,
        customHeaders: const {'X-Service-Token': headerSecret},
      ),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();
    await run.done;

    final message = events.whereType<DirectStreamError>().single.message;
    expect(message, isNot(contains(apiKey)));
    expect(message, isNot(contains(headerSecret)));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'OpenAI adapter redacts secrets before truncating provider errors',
    () async {
      const apiKey = 'LEAKME-secret-crossing-the-boundary';
      final reflected = '${List.filled(507, 'x').join()}$apiKey';
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: ${jsonEncode({
              'error': {'message': reflected},
            })}\n\n',
          ),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(apiKey: apiKey),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      final message = events.whereType<DirectStreamError>().single.message;
      expect(message, isNot(contains('LEAK')));
      expect(message.runes.length, kMaxDirectProviderErrorCharacters);
    },
  );

  test('provider error sanitizer fails closed for oversized secrets', () {
    final oversizedSecret = '${List.filled(8192, 'x').join()}LEAKING_TAIL';

    final message = sanitizeDirectProviderErrorMessage(
      'provider reflected LEAKING_TAIL',
      sensitiveValues: <String>[oversizedSecret],
    );

    expect(message, 'The provider reported an error.');
    expect(message, isNot(contains('LEAKING_TAIL')));
  });

  test('OpenAI adapter rejects a DONE-only Chat stream', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'event: model_load.end\ndata: {"type":"model_load.end"}\n\n'
          'data: {"usage":{"total_tokens":0}}\n\n'
          'data: [DONE]\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectProgressUpdate>(), hasLength(1));
    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(events.whereType<DirectStreamError>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter rejects cumulative streamed text over budget', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"choices":[{"delta":{"content":"12345"}}]}\n\n'
          'data: [DONE]\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      maxStreamCharacters: 4,
    );
    final run = adapter.startCompletion(
      _openAiProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('size limit'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter bounds decoded frames that emit no text', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"choices":[{"delta":{}}]}\n\n'
          'data: {"choices":[{"delta":{"content":"late"}}]}\n\n'
          'data: [DONE]\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      maxStreamEvents: 1,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('resource limit'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'OpenAI adapter enforces raw transfer and absolute time limits',
    () async {
      final oversizedHttp = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: {"choices":[{"delta":{"content":"answer"}}]}\n\n'
            'data: [DONE]\n\n',
          ),
        ], contentType: 'text/event-stream'),
      ]);
      final oversizedAdapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(oversizedHttp),
        closeClients: false,
        maxStreamBytes: 16,
      );

      final oversizedEvents = await oversizedAdapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(
        oversizedEvents.whereType<DirectStreamError>().single.message,
        contains('transfer limit'),
      );

      final heartbeatHttp = _HeartbeatAdapter(
        utf8.encode(': heartbeat\n\n'),
        contentType: 'text/event-stream',
      );
      // Heartbeats are not an answer: they cannot stretch the first wait.
      final heartbeatAdapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(heartbeatHttp),
        closeClients: false,
        streamFirstEventTimeout: const Duration(milliseconds: 15),
        streamIdleTimeout: const Duration(milliseconds: 100),
        streamMaxDuration: const Duration(milliseconds: 15),
      );

      final heartbeatEvents = await heartbeatAdapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(
        heartbeatEvents.whereType<DirectStreamError>().single.message,
        contains('waiting for data'),
      );
      expect(heartbeatHttp.sourceCancelled, isTrue);

      final jsonHeartbeatHttp = _HeartbeatAdapter(
        utf8.encode(' '),
        contentType: 'application/json',
      );
      final jsonHeartbeatAdapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(jsonHeartbeatHttp),
        closeClients: false,
        streamIdleTimeout: const Duration(milliseconds: 100),
        streamMaxDuration: const Duration(milliseconds: 15),
      );

      final jsonHeartbeatEvents = await jsonHeartbeatAdapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(
        jsonHeartbeatEvents.whereType<DirectStreamError>().single.message,
        contains('time limit'),
      );
      expect(jsonHeartbeatHttp.sourceCancelled, isTrue);
    },
  );

  test(
    'OpenAI adapter rejects an oversized SSE line before decoding',
    () async {
      final oversized = List.filled(64, 'x').join();
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('data: $oversized\n\n'),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        maxSseLineCharacters: 32,
        maxSseFrameDataCharacters: 128,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectContentDelta>(), isEmpty);
      expect(events.whereType<DirectStreamError>(), hasLength(1));
      expect(events.whereType<DirectStreamDone>(), isEmpty);
    },
  );

  test(
    'OpenAI adapter settles when source cancellation never completes',
    () async {
      final http = _NeverCompletingCancelAdapter(
        utf8.encode(': heartbeat\n\n'),
        contentType: 'text/event-stream',
      );
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        streamFirstEventTimeout: const Duration(milliseconds: 15),
        streamIdleTimeout: const Duration(milliseconds: 100),
        streamMaxDuration: const Duration(milliseconds: 15),
      );
      final run = adapter.startCompletion(
        _openAiProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        ),
      );

      final events = await run.events.toList().timeout(
        const Duration(seconds: 1),
      );
      await run.done.timeout(const Duration(seconds: 1));

      expect(
        events.whereType<DirectStreamError>().single.message,
        contains('waiting for data'),
      );
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      await http.cancellationStarted.future.timeout(const Duration(seconds: 1));
    },
  );

  test(
    'completion settles when cancelled before the stream is listened',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('data: [DONE]\n\n'),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final run = adapter.startCompletion(
        _openAiProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        ),
      );

      await run.cancel().timeout(const Duration(seconds: 1));

      expect(run.isCancelled, isTrue);
    },
  );

  test('Ollama adapter discovers and parses native NDJSON chat', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {
            'name': 'llava:latest',
            'size': 42,
            'details': {
              'families': ['llama', 'CLIP'],
            },
          },
        ],
      }),
      _Reply.json({
        'capabilities': ['completion', 'vision'],
      }),
      _Reply.stream([
        utf8.encode('{"provider_progress":{"phase":"load_start"}}\n'),
        utf8.encode(
          '{"thinking":"duplicate","message":{"thinking":"hmm","content":"Hi"}}\n',
        ),
        utf8.encode(
          '{"message":{"content":"!"},"done":true,"prompt_eval_count":2,"eval_count":3}',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _ollamaProfile();

    final models = await adapter.listModels(profile);
    final run = adapter.startCompletion(
      profile,
      DirectCompletionRequest(
        remoteModelId: models.single.id,
        messages: [
          DirectChatMessage(
            role: 'user',
            parts: const [
              DirectTextPart('describe'),
              DirectImagePart('data:image/png;base64,aW1hZ2U='),
            ],
          ),
        ],
        parameters: const {
          'model': 'forged-model',
          'messages': <Object>[],
          'stream': false,
          'think': 'high',
          'options': {'temperature': 0.25},
          'provider_extension': 'kept',
        },
      ),
    );
    final events = await run.events.toList();

    expect(models.single.isMultimodal, isTrue);
    expect(
      http.requests.first.uri.toString(),
      'http://localhost:11434/api/tags',
    );
    expect(http.requests[1].uri.toString(), 'http://localhost:11434/api/show');
    expect((http.requests[1].data as Map)['model'], 'llava:latest');
    expect(
      http.requests.last.uri.toString(),
      'http://localhost:11434/api/chat',
    );
    expect(
      events.whereType<DirectProgressUpdate>().single.phase,
      DirectProgressPhase.modelLoad,
    );
    expect(events.whereType<DirectReasoningDelta>().single.content, 'hmm');
    expect(
      events
          .whereType<DirectContentDelta>()
          .map((event) => event.content)
          .join(),
      'Hi!',
    );
    expect(
      events.whereType<DirectUsageUpdate>().single.usage['total_tokens'],
      5,
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final message =
        ((http.requests.last.data as Map)['messages'] as List).single as Map;
    final requestBody = http.requests.last.data as Map;
    expect(requestBody['model'], 'llava:latest');
    expect(requestBody['stream'], isTrue);
    expect(requestBody['think'], 'high');
    expect(requestBody['options'], {'temperature': 0.25});
    expect(requestBody['provider_extension'], 'kept');
    expect(message['images'], ['aW1hZ2U=']);
  });

  test('Ollama adapter reports models currently loaded by api/ps', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {'name': 'llama3.2:latest', 'model': 'llama3.2:latest'},
          {'name': 'vision:latest'},
        ],
      }),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final loaded = await adapter.listRunningModelIds(_ollamaProfile());

    expect(loaded, {'llama3.2:latest', 'vision:latest'});
    expect(http.requests.single.method, 'GET');
    expect(
      http.requests.single.uri.toString(),
      'http://localhost:11434/api/ps',
    );
  });

  test('Ollama adapter warms and unloads models with empty chats', () async {
    final http = _QueuedAdapter([
      _Reply.json({'done': true, 'done_reason': 'load'}),
      _Reply.json({'done': true, 'done_reason': 'unload'}),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _ollamaProfile();

    await adapter.loadModel(profile, 'llama3.2:latest', keepAlive: '30m');
    await adapter.unloadModel(profile, 'llama3.2:latest');

    expect(http.requests, hasLength(2));
    final loadBody = http.requests.first.data as Map;
    expect(loadBody['model'], 'llama3.2:latest');
    expect(loadBody['messages'], isEmpty);
    expect(loadBody['stream'], isFalse);
    expect(loadBody['keep_alive'], '30m');
    final unloadBody = http.requests.last.data as Map;
    expect(unloadBody['model'], 'llama3.2:latest');
    expect(unloadBody['messages'], isEmpty);
    expect(unloadBody['stream'], isFalse);
    expect(unloadBody['keep_alive'], 0);
  });

  test(
    'Ollama Cloud rejects local lifecycle calls before network I/O',
    () async {
      final http = _QueuedAdapter(<_Reply>[]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final profile = _ollamaProfile(baseUrl: 'https://ollama.com');

      await expectLater(
        adapter.listRunningModelIds(profile),
        throwsA(
          isA<DirectProviderException>().having(
            (error) => error.message,
            'message',
            contains('unavailable for Ollama Cloud'),
          ),
        ),
      );
      await expectLater(
        adapter.loadModel(profile, 'gpt-oss:120b-cloud'),
        throwsA(isA<DirectProviderException>()),
      );
      await expectLater(
        adapter.unloadModel(profile, 'gpt-oss:120b-cloud'),
        throwsA(isA<DirectProviderException>()),
      );
      expect(http.requests, isEmpty);
    },
  );

  test('Ollama completion applies its per-model keep-alive override', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"content":"ok"},"done":true,"eval_count":1}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _ollamaProfile(
      ollamaKeepAliveByModel: const {'llama3.2:latest': '-1'},
    );

    final events = await adapter
        .startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'llama3.2:latest',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    expect((http.requests.single.data as Map)['keep_alive'], -1);
  });

  test('Ollama replays prior assistant reasoning as thinking', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"content":"ok"},"done":true,"eval_count":1}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'llama3.2:latest',
            messages: [
              DirectChatMessage.text(role: 'user', text: 'hello'),
              DirectChatMessage(
                role: 'assistant',
                parts: const [DirectTextPart('hi')],
                reasoning: 'greeting back',
              ),
              DirectChatMessage.text(role: 'user', text: 'again'),
            ],
          ),
        )
        .events
        .toList();

    final messages = (http.requests.single.data as Map)['messages'] as List;
    expect(messages.map((message) => (message as Map)['thinking']), [
      null,
      'greeting back',
      null,
    ]);
    expect((messages[0] as Map).containsKey('thinking'), isFalse);
  });

  test('Ollama Cloud completion omits local keep-alive controls', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"content":"ok"},"done":true,"eval_count":1}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final profile = _ollamaProfile(
      baseUrl: 'https://ollama.com',
      ollamaKeepAliveByModel: const {'llama3.2:latest': '-1'},
    );

    final events = await adapter
        .startCompletion(
          profile,
          DirectCompletionRequest(
            remoteModelId: 'llama3.2:latest',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    expect((http.requests.single.data as Map), isNot(contains('keep_alive')));
    expect(profile.supportsOllamaModelLifecycle, isFalse);
  });

  test('Ollama keep-alive accepts documented values and rejects junk', () {
    expect(normalizeOllamaKeepAlive(' 10M '), '10m');
    expect(normalizeOllamaKeepAlive('1h30m'), '1h30m');
    expect(ollamaKeepAliveApiValue('3600'), 3600);
    expect(ollamaKeepAliveApiValue('-1'), -1);
    expect(
      () => normalizeOllamaKeepAlive('${List<String>.filled(60, '9').join()}h'),
      throwsFormatException,
    );
    expect(() => normalizeOllamaKeepAlive('tomorrow'), throwsFormatException);
  });

  test(
    'Ollama drops image-only non-user history and sends user images',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('{"message":{"content":"ok"},"done":true}\n'),
        ], contentType: 'application/x-ndjson'),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      await adapter
          .startCompletion(
            _ollamaProfile(),
            DirectCompletionRequest(
              remoteModelId: 'vision-model',
              messages: [
                DirectChatMessage(
                  role: 'system',
                  parts: const [
                    DirectImagePart('https://example.test/system-only.png'),
                  ],
                ),
                DirectChatMessage(
                  role: 'assistant',
                  parts: const [
                    DirectImagePart('https://example.test/assistant-only.png'),
                  ],
                ),
                DirectChatMessage(
                  role: 'system',
                  parts: const [
                    DirectTextPart('instructions'),
                    DirectImagePart('https://example.test/system.png'),
                  ],
                ),
                DirectChatMessage(
                  role: 'assistant',
                  parts: const [
                    DirectTextPart('previous answer'),
                    DirectImagePart('https://example.test/assistant.png'),
                  ],
                ),
                DirectChatMessage(
                  role: 'user',
                  parts: const [
                    DirectTextPart('describe'),
                    DirectImagePart('data:image/png;base64,dXNlcg=='),
                  ],
                ),
              ],
            ),
          )
          .events
          .toList();

      final body = http.requests.single.data as Map;
      final messages = body['messages'] as List;
      expect(messages, hasLength(3));
      expect((messages[0] as Map)['content'], 'instructions');
      expect((messages[0] as Map)['images'], isNull);
      expect((messages[1] as Map)['content'], 'previous answer');
      expect((messages[1] as Map)['images'], isNull);
      expect((messages[2] as Map)['images'], ['dXNlcg==']);
    },
  );

  test(
    'Ollama adapter settles when source cancellation never completes',
    () async {
      final http = _NeverCompletingCancelAdapter(
        utf8.encode('{"message":{"content":""},"done":false}\n'),
        contentType: 'application/x-ndjson',
      );
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        streamFirstEventTimeout: const Duration(milliseconds: 15),
        streamIdleTimeout: const Duration(milliseconds: 100),
        streamMaxDuration: const Duration(milliseconds: 15),
      );
      final run = adapter.startCompletion(
        _ollamaProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        ),
      );

      final events = await run.events.toList().timeout(
        const Duration(seconds: 1),
      );
      await run.done.timeout(const Duration(seconds: 1));

      expect(
        events.whereType<DirectStreamError>().single.message,
        contains('waiting for data'),
      );
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      await http.cancellationStarted.future.timeout(const Duration(seconds: 1));
    },
  );

  test('Ollama uses api/show capabilities for gemma3 vision support', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {
            'name': 'text-only',
            'details': {
              'families': ['llama'],
            },
          },
          {
            'name': 'gemma3:latest',
            'details': {
              'families': ['gemma3'],
            },
          },
        ],
      }),
      _Reply.json({
        'capabilities': ['completion'],
      }),
      _Reply.json({
        'capabilities': ['completion', 'VISION'],
      }),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(_ollamaProfile());

    expect(
      models.firstWhere((model) => model.id == 'text-only').isMultimodal,
      isFalse,
    );
    expect(
      models.firstWhere((model) => model.id == 'gemma3:latest').isMultimodal,
      isTrue,
    );
    expect(
      http.requests.where((request) => request.path == 'api/show'),
      hasLength(2),
    );
  });

  test('Ollama merges catalog and api/show capabilities', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {
            'name': 'catalog-vision',
            'details': {
              'families': ['llama'],
              'capabilities': ['VISION'],
            },
          },
        ],
      }),
      _Reply.json({
        'capabilities': ['completion'],
        'model_info': {'llama.context_length': 8192},
      }),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final model = (await adapter.listModels(_ollamaProfile())).single;

    expect(model.isMultimodal, isTrue);
    expect(model.capabilities['capabilities'], ['vision', 'completion']);
    expect(model.capabilities['context_length'], isNull);
  });

  test(
    'Ollama enriches deduped models concurrently without reordering them',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'models': [
            {
              'name': 'slow-vision',
              'details': {
                'families': ['llama'],
              },
            },
            {
              'name': 'fallback-text',
              'details': {
                'capabilities': ['completion'],
              },
            },
            {
              'name': 'slow-vision',
              'details': {
                'families': ['clip'],
              },
            },
          ],
        }),
        _Reply.json({
          'capabilities': ['completion', 'vision'],
        }, delay: const Duration(milliseconds: 40)),
        _Reply.stream(
          [utf8.encode('[]')],
          contentType: 'application/json',
          delay: const Duration(milliseconds: 5),
        ),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final models = await adapter.listModels(_ollamaProfile());

      expect(models.map((model) => model.id), ['slow-vision', 'fallback-text']);
      expect(models.first.isMultimodal, isTrue);
      expect(models.last.isMultimodal, isFalse);
      final showRequests = http.requests
          .where((request) => request.path == 'api/show')
          .toList(growable: false);
      expect(showRequests.map((request) => (request.data as Map)['model']), [
        'slow-vision',
        'fallback-text',
      ]);
      expect(http.maxConcurrentShowRequests, 2);
    },
  );

  test('Ollama keeps catalog when one api/show response is invalid', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {
            'name': 'text-only',
            'details': {
              'families': ['llama'],
            },
          },
        ],
      }),
      _Reply.stream([utf8.encode('[]')], contentType: 'application/json'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(_ollamaProfile());

    expect(models.single.id, 'text-only');
    expect(models.single.isMultimodal, isFalse);
  });

  test('Ollama recognizes older show vision metadata', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'models': [
          {
            'name': 'legacy-vision',
            'details': {
              'families': ['llama'],
            },
          },
        ],
      }),
      _Reply.json({
        'model_info': {'legacy.vision.embedding_length': 1024},
      }),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final models = await adapter.listModels(_ollamaProfile());

    expect(models.single.isMultimodal, isTrue);
  });

  test('Ollama adapter treats NDJSON EOF without done as an error', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('{"message":{"content":"partial"}}\n'),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>().single.content, 'partial');
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('done marker'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('Ollama adapter rejects a done-only stream', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('{"message":{"content":""},"done":true}\n'),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(events.whereType<DirectReasoningDelta>(), isEmpty);
    expect(events.whereType<DirectStreamError>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('Ollama adapter rejects whitespace-only completion content', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('{"message":{"content":"  \\n  "},"done":true}\n'),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>(), hasLength(1));
    expect(events.whereType<DirectStreamError>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'Ollama adapter preserves whitespace before real streamed text',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            '{"message":{"content":"  "},"done":false}\n'
            '{"message":{"content":"answer"},"done":true}\n',
          ),
        ], contentType: 'application/x-ndjson'),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _ollamaProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(
        events.whereType<DirectContentDelta>().map((event) => event.content),
        ['  ', 'answer'],
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('Ollama adapter redacts credentials from provider errors', () async {
    const apiKey = 'ollama-api-key-value';
    const headerSecret = 'ollama-header-value';
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({'error': 'Bearer $apiKey and $headerSecret\u0000\nprovider detail'})}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(
            apiKey: apiKey,
            customHeaders: const {'X-Service-Token': headerSecret},
          ),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    final message = events.whereType<DirectStreamError>().single.message;
    expect(message, isNot(contains(apiKey)));
    expect(message, isNot(contains(headerSecret)));
    expect(message, isNot(contains('\u0000')));
    expect(message, contains('provider detail'));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'Ollama adapter redacts secrets before truncating provider errors',
    () async {
      const apiKey = 'LEAKME-ollama-secret-crossing-the-boundary';
      final reflected = '${List.filled(507, 'x').join()}$apiKey';
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('${jsonEncode({'error': reflected})}\n'),
        ], contentType: 'application/x-ndjson'),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _ollamaProfile(apiKey: apiKey),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      final message = events.whereType<DirectStreamError>().single.message;
      expect(message, isNot(contains('LEAK')));
      expect(message.runes.length, kMaxDirectProviderErrorCharacters);
    },
  );

  test('Ollama adapter rejects malformed typed SDK stream events', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('{"message":{"content":42},"done":true}\n'),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('invalid response'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('Ollama adapter preserves reasoning_content proxy alias', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"reasoning_content":"think","content":"answer"},"done":true}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectReasoningDelta>().single.content, 'think');
    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('Ollama adapter rejects cumulative streamed text over budget', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode('{"message":{"content":"12345"},"done":true}\n'),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      maxStreamCharacters: 4,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('size limit'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('Ollama adapter bounds decoded frames that emit no text', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '{"message":{"content":""},"done":false}\n'
          '{"message":{"content":"late"},"done":true}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      maxStreamEvents: 1,
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('resource limit'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter preserves the LM Studio thinking alias', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"choices":[{"delta":{"thinking":"think","content":"answer"}}]}\n\n'
          'data: [DONE]\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectReasoningDelta>().single.content, 'think');
    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenAI adapter surfaces a streamed Chat refusal', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"choices":[{"delta":{"refusal":"Request declined."}}]}\n\n'
          'data: [DONE]\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectContentDelta>().single.content,
      'Request declined.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenAI adapter streams Responses API reasoning and owns routing keys', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_1',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': <Object>[],
        'usage': {'input_tokens': 2, 'output_tokens': 3, 'total_tokens': 5},
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'event: response.provider_progress\ndata: {"phase":"prompt","fraction":0.25}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning_summary_text.delta', 'output_index': 0, 'summary_index': 0, 'delta': 'summary '})}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning.delta', 'delta': 'detail'})}\n\n'
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'answer'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(
        openAiApiMode: DirectOpenAiApiMode.responses,
        apiKeyAuthMode: DirectApiKeyAuthMode.apiKeyHeader,
        apiVersion: '2025-04-01-preview',
      ),
      DirectCompletionRequest(
        remoteModelId: 'trusted-model',
        messages: [
          DirectChatMessage(
            role: 'system',
            parts: const [
              DirectImagePart('data:image/png;base64,c3lzdGVtLW9ubHk='),
            ],
          ),
          DirectChatMessage(
            role: 'assistant',
            parts: const [
              DirectImagePart('data:image/png;base64,YXNzaXN0YW50LW9ubHk='),
            ],
          ),
          DirectChatMessage.text(role: 'system', text: 'be concise'),
          DirectChatMessage.text(
            role: 'observer',
            text: 'compatible-provider extension role',
          ),
          DirectChatMessage(
            role: 'assistant',
            parts: const [
              DirectTextPart('previous answer'),
              DirectImagePart('data:image/png;base64,YXNzaXN0YW50'),
            ],
          ),
          DirectChatMessage(
            role: 'user',
            parts: const [
              DirectTextPart('describe'),
              DirectImagePart('data:image/png;base64,aW1hZ2U='),
            ],
          ),
        ],
        parameters: const {
          'model': 'forged-model',
          'input': 'forged-input',
          'stream': false,
          'store': false,
          'repeat_penalty': 1.1,
        },
      ),
    );

    final events = await run.events.toList();

    expect(
      events
          .whereType<DirectReasoningDelta>()
          .map((event) => event.content)
          .join(),
      'summary detail',
    );
    expect(events.whereType<DirectProgressUpdate>().single.fraction, 0.25);
    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    expect(
      events.whereType<DirectUsageUpdate>().single.usage['total_tokens'],
      5,
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));

    final sent = http.requests.single;
    expect(
      sent.uri.toString(),
      'https://api.test/v1/responses?api-version=2025-04-01-preview',
    );
    expect(sent.headers['api-key'], 'secret');
    expect(sent.headers['Authorization'], isNull);
    final body = sent.data as Map;
    expect(body['model'], 'trusted-model');
    expect(body['stream'], isTrue);
    expect(body['store'], isFalse);
    expect(body['repeat_penalty'], 1.1);
    final input = body['input'] as List;
    expect(input, hasLength(4));
    expect((input.first as Map)['type'], 'message');
    expect((input.first as Map)['role'], 'system');
    expect((input[1] as Map)['role'], 'observer');
    final assistantContent = (input[2] as Map)['content'] as List;
    expect((assistantContent.single as Map)['type'], 'output_text');
    final userContent = (input.last as Map)['content'] as List;
    expect((userContent.last as Map)['type'], 'input_image');
  });

  test(
    'OpenAI adapter normalizes a non-stream Responses API payload',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'id': 'resp_1',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'reasoning',
              'id': 'reason_1',
              'summary': [
                {'type': 'summary_text', 'text': 'json-think'},
              ],
            },
            {
              'type': 'message',
              'id': 'msg_1',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'json-answer'},
              ],
            },
          ],
          'usage': {'input_tokens': 2, 'output_tokens': 3, 'total_tokens': 5},
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final run = adapter.startCompletion(
        _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        ),
      );

      final events = await run.events.toList();

      expect(
        events.whereType<DirectReasoningDelta>().single.content,
        'json-think',
      );
      expect(
        events.whereType<DirectContentDelta>().single.content,
        'json-answer',
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'OpenAI adapter rejects whitespace-only Responses JSON output',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'id': 'resp_whitespace',
          'object': 'response',
          'created_at': 1,
          'status': 'completed',
          'output': [
            {
              'type': 'message',
              'id': 'msg_whitespace',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': ' \n\t '},
              ],
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectContentDelta>().single.content, ' \n\t ');
      expect(events.whereType<DirectStreamError>(), hasLength(1));
      expect(events.whereType<DirectStreamDone>(), isEmpty);
    },
  );

  test('OpenAI adapter surfaces a non-stream Responses refusal', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'id': 'resp_refusal',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'id': 'msg_refusal',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'refusal', 'refusal': 'Response declined.'},
            ],
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectContentDelta>().single.content,
      'Response declined.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenAI adapter rejects a cancelled non-stream Response', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'id': 'resp_cancelled',
        'object': 'response',
        'created_at': 1,
        'status': 'cancelled',
        'output': [
          {
            'type': 'message',
            'id': 'msg_partial',
            'role': 'assistant',
            'status': 'in_progress',
            'content': [
              {'type': 'output_text', 'text': 'partial output'},
            ],
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>(), isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('cancelled'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter surfaces a streamed Responses refusal', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_refusal',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': <Object>[],
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.refusal.delta', 'output_index': 0, 'content_index': 0, 'delta': 'Request declined.'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectContentDelta>().single.content,
      'Request declined.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'OpenAI adapter rejects a completed event with cancelled status',
    () async {
      final completed = {
        'type': 'response.completed',
        'response': {
          'id': 'resp_cancelled',
          'object': 'response',
          'created_at': 1,
          'status': 'cancelled',
          'output': [
            {
              'type': 'message',
              'id': 'msg_partial',
              'role': 'assistant',
              'status': 'in_progress',
              'content': [
                {'type': 'output_text', 'text': 'partial output'},
              ],
            },
          ],
        },
      };
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode('data: ${jsonEncode(completed)}\n\n'),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectContentDelta>(), isEmpty);
      expect(
        events.whereType<DirectStreamError>().single.message,
        contains('cancelled'),
      );
      expect(events.whereType<DirectStreamDone>(), isEmpty);
    },
  );

  test('Responses completion appends missing text and reasoning suffixes', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_1',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'reasoning',
            'id': 'reason_1',
            'summary': [
              {'type': 'summary_text', 'text': 'complete-thought'},
            ],
          },
          {
            'type': 'message',
            'id': 'msg_1',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'recovered-answer'},
            ],
          },
        ],
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.reasoning_summary_text.delta', 'output_index': 0, 'summary_index': 0, 'delta': 'complete-'})}\n\n'
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 1, 'content_index': 0, 'delta': 'recovered-'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events
          .whereType<DirectReasoningDelta>()
          .map((event) => event.content)
          .join(),
      'complete-thought',
    );
    expect(
      events
          .whereType<DirectContentDelta>()
          .map((event) => event.content)
          .join(),
      'recovered-answer',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('Responses completion keeps reasoning text and summary channels distinct', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_reasoning_channels',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'reasoning',
            'id': 'reason_channels',
            'content': [
              {'type': 'reasoning_text', 'text': 'detail-full'},
            ],
            'summary': [
              {'type': 'summary_text', 'text': 'summary-full'},
            ],
          },
          {
            'type': 'message',
            'id': 'msg_channels',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'answer'},
            ],
          },
        ],
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.reasoning_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'detail-full'})}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning_summary_text.delta', 'output_index': 0, 'summary_index': 0, 'delta': 'summary-full'})}\n\n'
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 1, 'content_index': 0, 'delta': 'answer'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events
          .whereType<DirectReasoningDelta>()
          .map((event) => event.content)
          .toList(),
      ['detail-full', 'summary-full'],
    );
    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('Responses completion preserves streamed reasoning item boundaries', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_reasoning_items',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'reasoning',
            'id': 'reason_1',
            'content': [
              {'type': 'reasoning_text', 'text': 'detail one'},
            ],
            'summary': [
              {'type': 'summary_text', 'text': 'summary one'},
            ],
          },
          {
            'type': 'reasoning',
            'id': 'reason_2',
            'content': [
              {'type': 'reasoning_text', 'text': 'detail two'},
            ],
            'summary': [
              {'type': 'summary_text', 'text': 'summary two'},
            ],
          },
          {
            'type': 'message',
            'id': 'msg_reasoning_items',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'answer'},
            ],
          },
        ],
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.reasoning_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'detail one'})}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning_text.delta', 'output_index': 1, 'content_index': 0, 'delta': 'detail two'})}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning_summary_text.delta', 'output_index': 0, 'summary_index': 0, 'delta': 'summary one'})}\n\n'
          'data: ${jsonEncode({'type': 'response.reasoning_summary_text.delta', 'output_index': 1, 'summary_index': 0, 'delta': 'summary two'})}\n\n'
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 2, 'content_index': 0, 'delta': 'answer'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(
      events
          .whereType<DirectReasoningDelta>()
          .map((event) => event.content)
          .join(),
      'detail one\ndetail twosummary one\nsummary two',
    );
    expect(events.whereType<DirectContentDelta>().single.content, 'answer');
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('Responses completion rejects divergent streamed output', () async {
    final completed = {
      'type': 'response.completed',
      'response': {
        'id': 'resp_divergent',
        'object': 'response',
        'created_at': 1,
        'status': 'completed',
        'output': [
          {
            'type': 'message',
            'id': 'msg_divergent',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'Goodbye'},
            ],
          },
        ],
      },
    };
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'Hello'})}\n\n'
          'data: ${jsonEncode(completed)}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectContentDelta>().single.content, 'Hello');
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('do not match'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test('OpenAI adapter requires a Responses API terminal event', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({'type': 'response.output_text.delta', 'output_index': 0, 'content_index': 0, 'delta': 'partial'})}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      ),
    );

    final events = await run.events.toList();

    expect(events.whereType<DirectContentDelta>().single.content, 'partial');
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('response.completed'),
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'OpenAI Responses advertises only trusted public function fields',
    () async {
      const credentialSentinel = 'credential-must-not-enter-json';
      const endpointSentinel = 'https://private-mcp.example.test/rpc';
      final http = _QueuedAdapter([
        _Reply.json(
          _responsesPayload(
            id: 'resp-final',
            output: [_responsesMessage('msg-final', 'Done.')],
          ),
        ),
      ]);
      final runtime = DirectToolRuntime(
        definitions: [
          DirectToolDefinition(
            name: 'mcp_deadbeef_weather',
            serverId: 'home',
            serverName: endpointSentinel,
            remoteName: 'weather',
            displayName: 'Weather',
            description: 'Looks up weather.',
            approvalFingerprint: 'a' * 64,
            inputSchema: const {
              'type': 'object',
              'properties': {
                'city': {'type': 'string'},
              },
            },
          ),
        ],
        requestApproval: (_, _, _) => throw StateError('not called'),
        execute: (_, _) => throw StateError('not called'),
      );

      final events =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(
                  openAiApiMode: DirectOpenAiApiMode.responses,
                  apiKey: credentialSentinel,
                ),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: runtime,
                ),
              )
              .events
              .toList();

      expect(events.whereType<DirectStreamDone>(), hasLength(1));
      final body = http.requests.single.data as Map<String, dynamic>;
      expect(body['parallel_tool_calls'], isFalse);
      expect(body['tools'], [
        {
          'type': 'function',
          'name': 'mcp_deadbeef_weather',
          'description': 'Looks up weather.',
          'parameters': {
            'type': 'object',
            'properties': {
              'city': {'type': 'string'},
            },
          },
          'strict': false,
        },
      ]);
      final encoded = jsonEncode(body);
      expect(encoded, isNot(contains(credentialSentinel)));
      expect(encoded, isNot(contains(endpointSentinel)));
    },
  );

  test(
    'OpenAI Responses streams fragments, replays reasoning, and merges usage',
    () async {
      final reasoning = <String, dynamic>{
        'type': 'reasoning',
        'id': 'reason-1',
        'summary': [
          {'type': 'summary_text', 'text': 'Need weather.'},
        ],
      };
      final preamble = _responsesMessage('msg-preamble', 'Checking.');
      final call = _responsesFunctionCall(
        id: 'fc-1',
        callId: 'call-1',
        arguments: '{"city":"Paris"}',
      );
      final first = _responsesPayload(
        id: 'resp-tool',
        output: [reasoning, preamble, call],
        usage: const {'input_tokens': 2, 'output_tokens': 3, 'total_tokens': 5},
      );
      final second = _responsesPayload(
        id: 'resp-final',
        output: [_responsesMessage('msg-final', 'It is sunny.')],
        usage: const {'input_tokens': 4, 'output_tokens': 5, 'total_tokens': 9},
      );
      final http = _QueuedAdapter([
        _responsesStream([
          {
            'type': 'response.reasoning_summary_text.delta',
            'output_index': 0,
            'summary_index': 0,
            'delta': 'Need weather.',
          },
          {
            'type': 'response.output_text.delta',
            'output_index': 1,
            'content_index': 0,
            'delta': 'Checking.',
          },
          {
            'type': 'response.output_item.added',
            'output_index': 2,
            'item': {...call, 'arguments': '', 'status': 'in_progress'},
          },
          {
            'type': 'response.function_call_arguments.delta',
            'output_index': 2,
            'item_id': 'fc-1',
            'delta': '{"city":"',
          },
          {
            'type': 'response.function_call_arguments.done',
            'output_index': 2,
            'item_id': 'fc-1',
            'name': 'mcp_deadbeef_weather',
            'arguments': '{"city":"Paris"}',
          },
          {
            'type': 'response.output_item.done',
            'output_index': 2,
            'item': call,
          },
          _responsesCompleted(first),
        ]),
        _responsesStream([
          {
            'type': 'response.output_text.delta',
            'output_index': 0,
            'content_index': 0,
            'delta': 'It is sunny.',
          },
          _responsesCompleted(second),
        ]),
      ]);
      Map<String, dynamic>? executedArguments;

      final events =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(
                    decision: DirectToolApprovalDecision.allowAlways,
                    requiresUserDecision: false,
                    execute: (arguments) async {
                      executedArguments = arguments;
                      return const DirectToolResult(
                        text: 'sunny',
                        value: {'forecast': 'sunny'},
                      );
                    },
                  ),
                ),
              )
              .events
              .toList();

      expect(executedArguments, {'city': 'Paris'});
      // The UI gets the structured value (web_search results become source
      // chips); the model still gets the text, asserted on the replay below.
      expect(events.whereType<DirectToolCallCompleted>().single.result, {
        'forecast': 'sunny',
      });
      expect(
        events.whereType<DirectContentDelta>().map((event) => event.content),
        ['Checking.', 'It is sunny.'],
      );
      expect(
        events.whereType<DirectReasoningDelta>().single.content,
        'Need weather.',
      );
      expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
      expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
      expect(
        events.whereType<DirectMcpApprovalResolved>().single.decision,
        DirectToolApprovalDecision.allowAlways,
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
      final usage = events.whereType<DirectUsageUpdate>().single.usage;
      expect(usage, {
        'input_tokens': 6,
        'output_tokens': 8,
        'total_tokens': 14,
        'prompt_tokens': 4,
        'completion_tokens': 5,
      });
      final summary = UsageSummary.fromUsage(usage);
      expect((summary.promptTokens, summary.generationTokens), (6, 8));
      expect(summary.contextTokens, 9);

      final replay =
          (http.requests.last.data as Map<String, dynamic>)['input'] as List;
      expect(
        replay.map((item) => (item as Map)['type']),
        containsAllInOrder([
          'message',
          'reasoning',
          'message',
          'function_call',
          'function_call_output',
        ]),
      );
      final output = replay.last as Map;
      expect(output['call_id'], 'call-1');
      expect(output['output'], 'sunny');
    },
  );

  test(
    'OpenAI Responses accepts completed-only and JSON function calls',
    () async {
      for (final jsonMode in const [false, true]) {
        final first = _responsesPayload(
          id: 'resp-tool',
          output: [
            _responsesFunctionCall(
              id: 'fc-1',
              callId: 'call-1',
              arguments: '{"city":"Paris"}',
            ),
          ],
        );
        final finalResponse = _responsesPayload(
          id: 'resp-final',
          output: [_responsesMessage('msg-final', 'Sunny.')],
        );
        final http = _QueuedAdapter([
          if (jsonMode)
            _Reply.json(first)
          else
            _responsesStream([_responsesCompleted(first)]),
          if (jsonMode)
            _Reply.json(finalResponse)
          else
            _responsesStream([_responsesCompleted(finalResponse)]),
        ]);

        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                  DirectCompletionRequest(
                    remoteModelId: 'model',
                    messages: [
                      DirectChatMessage.text(role: 'user', text: 'weather'),
                    ],
                    tools: _localToolRuntime(),
                  ),
                )
                .events
                .toList();

        expect(
          events.whereType<DirectContentDelta>().single.content,
          'Sunny.',
          reason: 'jsonMode=$jsonMode',
        );
        expect(
          events.whereType<DirectToolCallCompleted>(),
          hasLength(1),
          reason: 'jsonMode=$jsonMode',
        );
        final replay =
            (http.requests.last.data as Map<String, dynamic>)['input'] as List;
        expect(
          replay.map((item) => (item as Map)['type']),
          containsAllInOrder(['function_call', 'function_call_output']),
          reason: 'jsonMode=$jsonMode',
        );
      }
    },
  );

  test(
    'OpenAI Responses handles allow, deny, and local tool failure',
    () async {
      final cases =
          <
            ({
              String name,
              DirectToolApprovalDecision decision,
              bool throws,
              String output,
              bool starts,
            })
          >[
            (
              name: 'allow',
              decision: DirectToolApprovalDecision.allowOnce,
              throws: false,
              output: 'sunny',
              starts: true,
            ),
            (
              name: 'deny',
              decision: DirectToolApprovalDecision.deny,
              throws: false,
              output: 'The user denied this tool call.',
              starts: false,
            ),
            (
              name: 'failure',
              decision: DirectToolApprovalDecision.allowOnce,
              throws: true,
              output: 'The local tool call failed.',
              starts: true,
            ),
          ];
      for (final testCase in cases) {
        final first = _responsesPayload(
          id: 'resp-tool',
          output: [_responsesFunctionCall(id: 'fc-1', callId: 'call-1')],
        );
        final http = _QueuedAdapter([
          _Reply.json(first),
          _Reply.json(
            _responsesPayload(
              id: 'resp-final',
              output: [_responsesMessage('msg-final', 'Finished.')],
            ),
          ),
        ]);

        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                  DirectCompletionRequest(
                    remoteModelId: 'model',
                    messages: [
                      DirectChatMessage.text(role: 'user', text: 'weather'),
                    ],
                    tools: _localToolRuntime(
                      decision: testCase.decision,
                      execute: (_) async {
                        if (testCase.throws) {
                          throw StateError('fixture failure');
                        }
                        return const DirectToolResult(text: 'sunny');
                      },
                    ),
                  ),
                )
                .events
                .toList();

        final replay =
            (http.requests.last.data as Map<String, dynamic>)['input'] as List;
        expect(
          (replay.last as Map)['output'],
          testCase.output,
          reason: testCase.name,
        );
        expect(
          events.whereType<DirectToolCallStarted>().isNotEmpty,
          testCase.starts,
          reason: testCase.name,
        );
        expect(
          events.whereType<DirectToolCallCompleted>().single.isError,
          testCase.name != 'allow',
          reason: testCase.name,
        );
        expect(events.whereType<DirectStreamDone>(), hasLength(1));
      }
    },
  );

  test(
    'OpenAI Responses rejects malformed and duplicate function calls',
    () async {
      final malformedCases =
          <({String name, List<Map<String, dynamic>> output})>[
            (
              name: 'non-object arguments',
              output: [
                _responsesFunctionCall(
                  id: 'fc-1',
                  callId: 'call-1',
                  arguments: '[]',
                ),
              ],
            ),
            (
              name: 'unknown function',
              output: [
                _responsesFunctionCall(
                  id: 'fc-1',
                  callId: 'call-1',
                  name: 'unknown_function',
                ),
              ],
            ),
            (
              name: 'duplicate call id',
              output: [
                _responsesFunctionCall(id: 'fc-1', callId: 'duplicate'),
                _responsesFunctionCall(id: 'fc-2', callId: 'duplicate'),
              ],
            ),
          ];
      for (final testCase in malformedCases) {
        final http = _QueuedAdapter([
          _Reply.json(
            _responsesPayload(id: 'resp-tool', output: testCase.output),
          ),
        ]);
        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                  DirectCompletionRequest(
                    remoteModelId: 'model',
                    messages: [
                      DirectChatMessage.text(role: 'user', text: 'weather'),
                    ],
                    tools: _localToolRuntime(),
                  ),
                )
                .events
                .toList();

        expect(
          events.whereType<DirectStreamError>(),
          hasLength(1),
          reason: testCase.name,
        );
        expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
        expect(http.requests, hasLength(1));
      }

      final call = _responsesFunctionCall(id: 'fc-1', callId: 'call-1');
      final conflictingHttp = _QueuedAdapter([
        _responsesStream([
          {
            'type': 'response.output_item.added',
            'output_index': 0,
            'item': {...call, 'status': 'in_progress'},
          },
          {
            'type': 'response.function_call_arguments.done',
            'output_index': 0,
            'item_id': 'fc-1',
            'name': 'conflicting_name',
            'arguments': '{}',
          },
        ]),
      ]);
      final conflictingEvents =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(conflictingHttp),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(),
                ),
              )
              .events
              .toList();
      expect(conflictingEvents.whereType<DirectStreamError>(), hasLength(1));
      expect(
        conflictingEvents.whereType<DirectMcpApprovalRequested>(),
        isEmpty,
      );
    },
  );

  test('OpenAI Responses bounds arguments while streaming', () async {
    final oversized = 'x' * (kDirectMaxToolArgumentBytes + 1);
    final http = _QueuedAdapter([
      _responsesStream([
        {
          'type': 'response.function_call_arguments.delta',
          'output_index': 0,
          'item_id': 'fc-1',
          'delta': oversized,
        },
      ]),
    ]);

    final events =
        await OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            )
            .startCompletion(
              _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(),
              ),
            )
            .events
            .toList();

    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('too large'),
    );
    expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
  });

  test(
    'OpenAI Responses rejects native and unknown tools with a runtime',
    () async {
      for (final type in const [
        'mcp_call',
        'computer_call_output',
        'future_tool_call',
      ]) {
        final http = _QueuedAdapter([
          _Reply.json(
            _responsesPayload(
              id: 'resp-unsupported',
              output: [
                {'type': type},
              ],
            ),
          ),
        ]);

        final events =
            await OpenAiCompatibleAdapter(
                  dioFactory: (_) => _dio(http),
                  closeClients: false,
                )
                .startCompletion(
                  _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                  DirectCompletionRequest(
                    remoteModelId: 'model',
                    messages: [
                      DirectChatMessage.text(role: 'user', text: 'weather'),
                    ],
                    tools: _localToolRuntime(),
                  ),
                )
                .events
                .toList();

        expect(
          events.whereType<DirectStreamError>().single.message,
          kDirectToolCallingUnsupportedMessage,
          reason: type,
        );
        expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
      }
    },
  );

  test('OpenAI Responses executes multiple calls sequentially', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-tools',
          output: [
            _responsesFunctionCall(
              id: 'fc-1',
              callId: 'call-1',
              arguments: '{"city":"Paris"}',
            ),
            _responsesFunctionCall(
              id: 'fc-2',
              callId: 'call-2',
              arguments: '{"city":"Rome"}',
            ),
          ],
        ),
      ),
      _Reply.json(
        _responsesPayload(
          id: 'resp-final',
          output: [_responsesMessage('msg-final', 'Both done.')],
        ),
      ),
    ]);
    final order = <String>[];

    final events =
        await OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            )
            .startCompletion(
              _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(
                  execute: (arguments) async {
                    order.add(arguments['city'] as String);
                    return DirectToolResult(text: '${arguments['city']} sunny');
                  },
                ),
              ),
            )
            .events
            .toList();

    expect(order, ['Paris', 'Rome']);
    expect(
      events.whereType<DirectToolCallCompleted>().map((event) => event.id),
      ['call-1', 'call-2'],
    );
    final replay =
        (http.requests.last.data as Map<String, dynamic>)['input'] as List;
    expect(
      replay
          .where((item) => (item as Map)['type'] == 'function_call_output')
          .map((item) => (item as Map)['call_id']),
      ['call-1', 'call-2'],
    );
  });

  test(
    'OpenAI Responses asks for a final answer at the round backstop',
    () async {
      final http = _QueuedAdapter([
        for (var round = 0; round < kDirectToolRoundBackstop; round++)
          _Reply.json(
            _responsesPayload(
              id: 'resp-$round',
              output: [
                _responsesFunctionCall(id: 'fc-$round', callId: 'call-$round'),
              ],
            ),
          ),
        _Reply.json(
          _responsesPayload(
            id: 'resp-final',
            output: [_responsesMessage('msg-final', 'Here is what I found.')],
          ),
        ),
      ]);

      final events =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(),
                ),
              )
              .events
              .toList();

      expect(http.requests, hasLength(kDirectToolRoundBackstop + 1));
      final bodies = [
        for (final request in http.requests)
          request.data as Map<String, dynamic>,
      ];
      expect(
        bodies
            .take(kDirectToolRoundBackstop)
            .map((body) => body['tool_choice']),
        everyElement(isNull),
      );
      expect(bodies.last['tool_choice'], 'none');
      expect(bodies.last['tools'], isNotEmpty);
      final lastOutput = (bodies.last['input'] as List).last as Map;
      expect(lastOutput['type'], 'function_call_output');
      expect(
        lastOutput['output'] as String,
        endsWith(kDirectFinalAnswerToolNote),
      );
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(
        events
            .whereType<DirectContentDelta>()
            .map((event) => event.content)
            .join(),
        'Here is what I found.',
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('OpenAI Responses runs calls past the old total call limit', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-many',
          output: [
            for (var index = 0; index < kDirectMaxToolCalls; index++)
              _responsesFunctionCall(id: 'fc-$index', callId: 'call-$index'),
          ],
        ),
      ),
      _Reply.json(
        _responsesPayload(
          id: 'resp-one-more',
          output: [
            _responsesFunctionCall(id: 'fc-extra', callId: 'call-extra'),
          ],
        ),
      ),
      _Reply.json(
        _responsesPayload(
          id: 'resp-final',
          output: [_responsesMessage('msg-final', 'All done.')],
        ),
      ),
    ]);
    var executions = 0;

    final events =
        await OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            )
            .startCompletion(
              _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(
                  execute: (_) async {
                    executions += 1;
                    return const DirectToolResult(text: 'sunny');
                  },
                ),
              ),
            )
            .events
            .toList();

    expect(executions, kDirectMaxToolCalls + 1);
    expect(http.requests, hasLength(3));
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'OpenAI Chat asks for a final answer after repeated tool failures',
    () async {
      final http = _QueuedAdapter([
        for (var round = 0; round < kDirectMaxConsecutiveToolFailures; round++)
          _Reply.json(_chatToolCallPayload('call-$round')),
        _Reply.json(_chatAnswerPayload('Search is unavailable right now.')),
      ]);
      var executions = 0;

      final events =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(
                    execute: (_) async {
                      executions += 1;
                      return const DirectToolResult(
                        text: '{"error":"blocked"}',
                        isError: true,
                      );
                    },
                  ),
                ),
              )
              .events
              .toList();

      expect(executions, kDirectMaxConsecutiveToolFailures);
      expect(http.requests, hasLength(kDirectMaxConsecutiveToolFailures + 1));
      final bodies = [
        for (final request in http.requests)
          request.data as Map<String, dynamic>,
      ];
      expect(
        bodies
            .take(kDirectMaxConsecutiveToolFailures)
            .map((body) => body['tool_choice']),
        everyElement(isNull),
      );
      expect(bodies.last['tool_choice'], 'none');
      final lastMessage = (bodies.last['messages'] as List).last as Map;
      expect(lastMessage['role'], 'tool');
      expect(
        lastMessage['content'],
        '{"error":"blocked"}\n\n$kDirectFinalAnswerToolNote',
      );
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(
        events
            .whereType<DirectContentDelta>()
            .map((event) => event.content)
            .join(),
        'Search is unavailable right now.',
      );
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'OpenAI Chat reports a model that keeps calling tools at the final answer',
    () async {
      final http = _QueuedAdapter([
        for (var round = 0; round <= kDirectMaxConsecutiveToolFailures; round++)
          _Reply.json(_chatToolCallPayload('call-$round')),
      ]);
      var executions = 0;

      final events =
          await OpenAiCompatibleAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _openAiProfile(),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(
                    execute: (_) async {
                      executions += 1;
                      return const DirectToolResult(
                        text: 'failed',
                        isError: true,
                      );
                    },
                  ),
                ),
              )
              .events
              .toList();

      // The call in the final response is not run.
      expect(executions, kDirectMaxConsecutiveToolFailures);
      expect(
        events.whereType<DirectToolCallCompleted>(),
        hasLength(kDirectMaxConsecutiveToolFailures),
      );
      expect(
        events.whereType<DirectStreamError>().single.message,
        kDirectToolLoopNoAnswerMessage,
      );
      expect(events.whereType<DirectStreamDone>(), isEmpty);
    },
  );

  group('Ollama context window', () {
    final modelKey = DirectModelId.encode('ollama-one', 'model');
    int? chosenLimit(String directModelId) =>
        directModelId == modelKey ? 32768 : null;
    Map<String, dynamic> body(RequestOptions request) =>
        request.data as Map<String, dynamic>;

    test('every request for the model sends the chosen limit', () async {
      final http = _QueuedAdapter([
        _ollamaToolCallReply(),
        _ollamaAnswerReply('Sunny.'),
        _ollamaAnswerReply('A short summary.'),
        _Reply.json({'model': 'model', 'done': true}),
        _Reply.json({'model': 'model', 'done': true}),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        contextWindowFor: chosenLimit,
      );
      final profile = _ollamaProfile();

      // A tool loop: both rounds must ask for the same window, or Ollama
      // reloads the model between them.
      await adapter
          .startCompletion(
            profile,
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
              tools: _localToolRuntime(),
            ),
          )
          .events
          .toList();
      // The history summary keeps its own options.
      await adapter
          .startCompletion(
            profile,
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'sum up')],
              parameters: const {
                'options': {'num_predict': 64},
              },
            ),
          )
          .events
          .toList();
      await adapter.loadModel(profile, 'model');
      await adapter.unloadModel(profile, 'model');

      expect(
        [for (final request in http.requests) body(request)['options']],
        [
          {'num_ctx': 32768},
          {'num_ctx': 32768},
          {'num_predict': 64, 'num_ctx': 32768},
          {'num_ctx': 32768},
          {'num_ctx': 32768},
        ],
      );
    });

    test('without a chosen limit the server keeps its own window', () async {
      final http = _QueuedAdapter([
        _ollamaAnswerReply('Hi.'),
        _Reply.json({'model': 'other', 'done': true}),
      ]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        contextWindowFor: chosenLimit,
      );

      await adapter
          .startCompletion(
            _ollamaProfile(),
            DirectCompletionRequest(
              remoteModelId: 'other',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();
      await adapter.loadModel(_ollamaProfile(), 'other');

      for (final request in http.requests) {
        expect(body(request).containsKey('options'), isFalse);
      }
    });

    test('Ollama Cloud never gets num_ctx', () async {
      final http = _QueuedAdapter([_ollamaAnswerReply('Hi.')]);
      final adapter = OllamaAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
        contextWindowFor: (_) => 32768,
      );

      await adapter
          .startCompletion(
            _ollamaProfile(baseUrl: 'https://ollama.com'),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(body(http.requests.single).containsKey('options'), isFalse);
    });
  });

  test('Ollama rejects a response with too many tool calls', () async {
    final http = _QueuedAdapter([
      _ollamaToolCallReply(count: kDirectMaxToolCalls + 1),
    ]);
    var executions = 0;

    final events =
        await OllamaAdapter(dioFactory: (_) => _dio(http), closeClients: false)
            .startCompletion(
              _ollamaProfile(),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(
                  execute: (_) async {
                    executions += 1;
                    return const DirectToolResult(text: 'sunny');
                  },
                ),
              ),
            )
            .events
            .toList();

    expect(executions, 0);
    expect(http.requests, hasLength(1));
    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('too many tool calls in one response'),
    );
  });

  test('Ollama leaves tools out of the final answer request', () async {
    final http = _QueuedAdapter([
      for (var round = 0; round < kDirectMaxConsecutiveToolFailures; round++)
        _ollamaToolCallReply(),
      _ollamaAnswerReply('I could not look that up.'),
    ]);

    final events =
        await OllamaAdapter(dioFactory: (_) => _dio(http), closeClients: false)
            .startCompletion(
              _ollamaProfile(),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(
                  execute: (_) async =>
                      const DirectToolResult(text: 'failed', isError: true),
                ),
              ),
            )
            .events
            .toList();

    expect(http.requests, hasLength(kDirectMaxConsecutiveToolFailures + 1));
    final bodies = [
      for (final request in http.requests) request.data as Map<String, dynamic>,
    ];
    expect(
      bodies
          .take(kDirectMaxConsecutiveToolFailures)
          .map((body) => body['tools']),
      everyElement(isNotEmpty),
    );
    expect(bodies.last.containsKey('tools'), isFalse);
    final lastMessage = (bodies.last['messages'] as List).last as Map;
    expect(lastMessage['role'], 'tool');
    expect(lastMessage['content'], 'failed\n\n$kDirectFinalAnswerToolNote');
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test('OpenAI Responses enforces the response replay byte limit', () async {
    final replaySizedText = base64Encode(Uint8List(6 * 1024 * 1024));
    var executions = 0;
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-large-replay',
          output: [
            _responsesMessage('msg-large', replaySizedText),
            _responsesFunctionCall(id: 'fc-1', callId: 'call-1'),
          ],
        ),
      ),
    ]);

    final events =
        await OpenAiCompatibleAdapter(
              dioFactory: (_) => _dio(http),
              closeClients: false,
            )
            .startCompletion(
              _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
              DirectCompletionRequest(
                remoteModelId: 'model',
                messages: [
                  DirectChatMessage.text(role: 'user', text: 'weather'),
                ],
                tools: _localToolRuntime(
                  execute: (_) async {
                    executions += 1;
                    return const DirectToolResult(text: 'sunny');
                  },
                ),
              ),
            )
            .events
            .toList();

    expect(
      events.whereType<DirectStreamError>().single.message,
      contains('response replay limit'),
    );
    expect(executions, 0);
    expect(events.whereType<DirectToolCallCompleted>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), isEmpty);
    expect(http.requests, hasLength(1));
  });

  test('OpenAI Responses cancellation interrupts pending approval', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-tool',
          output: [_responsesFunctionCall(id: 'fc-1', callId: 'call-1')],
        ),
      ),
    ]);
    final pendingDecision = Completer<DirectToolApprovalDecision>();
    final run =
        OpenAiCompatibleAdapter(
          dioFactory: (_) => _dio(http),
          closeClients: false,
        ).startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(approvalDecision: pendingDecision.future),
          ),
        );
    final approvalRequested = Completer<void>();
    final streamDone = Completer<void>();
    final events = <DirectStreamEvent>[];
    final subscription = run.events.listen((event) {
      events.add(event);
      if (event is DirectMcpApprovalRequested &&
          !approvalRequested.isCompleted) {
        approvalRequested.complete();
      }
    }, onDone: streamDone.complete);
    addTearDown(subscription.cancel);

    await approvalRequested.future.timeout(const Duration(seconds: 1));
    await run.cancel().timeout(const Duration(seconds: 1));
    await streamDone.future.timeout(const Duration(seconds: 1));

    expect(pendingDecision.isCompleted, isFalse);
    expect(events.whereType<DirectToolCallStarted>(), isEmpty);
    expect(events.whereType<DirectToolCallCompleted>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), isEmpty);
    expect(http.requests, hasLength(1));
  });

  test('OpenAI Responses cancellation interrupts pending execution', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-tool',
          output: [_responsesFunctionCall(id: 'fc-1', callId: 'call-1')],
        ),
      ),
    ]);
    final pendingExecution = Completer<DirectToolResult>();
    final run =
        OpenAiCompatibleAdapter(
          dioFactory: (_) => _dio(http),
          closeClients: false,
        ).startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(execute: (_) => pendingExecution.future),
          ),
        );
    final executionStarted = Completer<void>();
    final streamDone = Completer<void>();
    final events = <DirectStreamEvent>[];
    final subscription = run.events.listen((event) {
      events.add(event);
      if (event is DirectToolCallStarted && !executionStarted.isCompleted) {
        executionStarted.complete();
      }
    }, onDone: streamDone.complete);
    addTearDown(subscription.cancel);

    await executionStarted.future.timeout(const Duration(seconds: 1));
    await run.cancel().timeout(const Duration(seconds: 1));
    await streamDone.future.timeout(const Duration(seconds: 1));

    expect(pendingExecution.isCompleted, isFalse);
    expect(events.whereType<DirectToolCallStarted>(), hasLength(1));
    expect(events.whereType<DirectToolCallCompleted>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), isEmpty);
    expect(http.requests, hasLength(1));
  });

  test('OpenAI Responses cancellation after tool completion prevents another request', () async {
    final http = _QueuedAdapter([
      _Reply.json(
        _responsesPayload(
          id: 'resp-tool',
          output: [_responsesFunctionCall(id: 'fc-1', callId: 'call-1')],
        ),
      ),
      _Reply.json(
        _responsesPayload(
          id: 'resp-final',
          output: [_responsesMessage('msg-final', 'Finished.')],
        ),
      ),
    ]);
    final pendingExecution = Completer<DirectToolResult>();
    final dio = _CountingPostDio(http);
    final run =
        OpenAiCompatibleAdapter(
          dioFactory: (_) => dio,
          closeClients: false,
        ).startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(execute: (_) => pendingExecution.future),
          ),
        );
    final executionStarted = Completer<void>();
    final streamDone = Completer<void>();
    final events = <DirectStreamEvent>[];
    final subscription = run.events.listen((event) {
      events.add(event);
      if (event is DirectToolCallStarted && !executionStarted.isCompleted) {
        executionStarted.complete();
      }
    }, onDone: streamDone.complete);
    addTearDown(subscription.cancel);

    await executionStarted.future.timeout(const Duration(seconds: 1));
    pendingExecution.complete(const DirectToolResult(text: 'sunny'));
    final cancelFuture = run.cancel();
    await cancelFuture.timeout(const Duration(seconds: 1));
    await streamDone.future.timeout(const Duration(seconds: 1));

    expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
    expect(dio.postCount, 1);
    expect(http.requests, hasLength(1));
  });

  test(
    'OpenAI Chat cancellation after tool completion prevents another request',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': '',
                'tool_calls': [
                  {
                    'id': 'call-1',
                    'type': 'function',
                    'function': {
                      'name': 'mcp_deadbeef_weather',
                      'arguments': '{"city":"Paris"}',
                    },
                  },
                ],
              },
            },
          ],
        }),
        _Reply.json({
          'choices': [
            {
              'message': {'role': 'assistant', 'content': 'Finished.'},
            },
          ],
        }),
      ]);
      final pendingExecution = Completer<DirectToolResult>();
      final dio = _CountingPostDio(http);
      final run =
          OpenAiCompatibleAdapter(
            dioFactory: (_) => dio,
            closeClients: false,
          ).startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
              tools: _localToolRuntime(execute: (_) => pendingExecution.future),
            ),
          );
      final executionStarted = Completer<void>();
      final streamDone = Completer<void>();
      final events = <DirectStreamEvent>[];
      final subscription = run.events.listen((event) {
        events.add(event);
        if (event is DirectToolCallStarted && !executionStarted.isCompleted) {
          executionStarted.complete();
        }
      }, onDone: streamDone.complete);
      addTearDown(subscription.cancel);

      await executionStarted.future.timeout(const Duration(seconds: 1));
      pendingExecution.complete(const DirectToolResult(text: 'sunny'));
      final cancelFuture = run.cancel();
      await cancelFuture.timeout(const Duration(seconds: 1));
      await streamDone.future.timeout(const Duration(seconds: 1));

      expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      expect(dio.postCount, 1);
      expect(http.requests, hasLength(1));
    },
  );

  test('OpenAI Chat executes fragmented local tool calls sequentially', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {'index': 0, 'id': 'call_'},
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': '1',
                      'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"Paris"}'},
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'It is sunny.'},
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    var executions = 0;
    Map<String, dynamic>? executedArguments;
    final runtime = _localToolRuntime(
      decision: DirectToolApprovalDecision.allowSession,
      requiresUserDecision: false,
      execute: (arguments) async {
        executions++;
        executedArguments = arguments;
        return const DirectToolResult(text: 'sunny');
      },
    );
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: runtime,
          ),
        )
        .events
        .toList();

    expect(executions, 1);
    expect(executedArguments, {'city': 'Paris'});
    expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
    expect(
      events.whereType<DirectMcpApprovalResolved>().single.decision,
      DirectToolApprovalDecision.allowSession,
    );
    expect(events.whereType<DirectToolCallStarted>(), hasLength(1));
    expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
    expect(
      events.whereType<DirectContentDelta>().single.content,
      'It is sunny.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    expect(
      (secondRequest['messages'] as List).map(
        (message) => (message as Map)['role'],
      ),
      containsAllInOrder(['user', 'assistant', 'tool']),
    );
  });

  test('OpenAI Chat cancels a completed tool-round transport before replay', () async {
    var executedCalls = 0;
    final http = _NeverEndingStreamAdapter(
      utf8.encode(
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 0,
                    'id': 'call-1',
                    'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"Paris"}'},
                  },
                ],
              },
            },
          ],
        })}\n\n'
        'data: [DONE]\n\n'
        'data: ${jsonEncode({
          'choices': [
            {
              'delta': {
                'tool_calls': [
                  {
                    'index': 1,
                    'id': 'call-after-done',
                    'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"London"}'},
                  },
                ],
              },
            },
          ],
        })}\n\n',
      ),
      contentType: 'text/event-stream',
      next: _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'Sunny.'},
          },
        ],
      }),
    );
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      successDrainTimeout: const Duration(milliseconds: 25),
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              execute: (_) async {
                executedCalls++;
                return const DirectToolResult(text: 'sunny');
              },
            ),
          ),
        )
        .events
        .toList()
        .timeout(const Duration(seconds: 1));

    expect(http.requestCount, 2);
    expect(http.secondStartedAfterTransportCancel, isTrue);
    expect(executedCalls, 1);
    expect(events.whereType<DirectToolCallStarted>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'OpenAI Chat keeps the latest cumulative usage within a round',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {'content': 'Hi'},
                },
              ],
              'usage': {'prompt_tokens': 2, 'completion_tokens': 1},
            })}\n\n',
          ),
          utf8.encode(
            'data: ${jsonEncode({
              'choices': const [],
              'usage': {'prompt_tokens': 2, 'completion_tokens': 2},
            })}\n\n',
          ),
          utf8.encode('data: [DONE]\n\n'),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
              tools: _localToolRuntime(),
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectUsageUpdate>().single.usage, {
        'prompt_tokens': 2,
        'completion_tokens': 2,
      });
    },
  );

  test('OpenAI Chat supports a JSON tool round', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'usage': {'prompt_tokens': 4, 'completion_tokens': 2},
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'thinking': 'I should check.',
              'content': '',
              'tool_calls': [
                {
                  'id': 'call-1',
                  'type': 'function',
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': '{"city":"Paris"}',
                  },
                },
              ],
            },
          },
        ],
      }),
      _Reply.json({
        'usage': {'prompt_tokens': 3, 'completion_tokens': 5},
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'Sunny.'},
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(),
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
    expect(
      events.whereType<DirectReasoningDelta>().single.content,
      'I should check.',
    );
    expect(events.whereType<DirectContentDelta>().single.content, 'Sunny.');
    // As Open WebUI merges them: the reply's counts add up, the last call's
    // stay in prompt_tokens/completion_tokens.
    final usage = events.whereType<DirectUsageUpdate>().single.usage;
    expect(usage, {
      'prompt_tokens': 3,
      'completion_tokens': 5,
      'input_tokens': 7,
      'output_tokens': 7,
      'total_tokens': 14,
    });
    final summary = UsageSummary.fromUsage(usage);
    expect((summary.promptTokens, summary.generationTokens), (7, 7));
    // The second call resent the first's prompt: the window held 3 + 5, not
    // the 14 the two calls add up to.
    expect(summary.contextTokens, 8);
    final replay = http.requests.last.data as Map<String, dynamic>;
    expect(
      ((replay['messages'] as List)[1] as Map)['reasoning_content'],
      'I should check.',
    );
    expect(events.whereType<DirectStreamError>(), isEmpty);
  });

  test('OpenAI Chat rejects duplicate tool call identities', () async {
    final payload = {
      'choices': [
        {
          'message': {
            'role': 'assistant',
            'content': '',
            'tool_calls': [
              for (final index in [0, 1])
                {
                  'index': index,
                  'id': 'duplicate',
                  'type': 'function',
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': '{"city":"Paris"}',
                  },
                },
            ],
          },
        },
      ],
    };
    final replies = [
      _Reply.json(payload),
      _Reply.stream([
        utf8.encode('data: ${jsonEncode(payload)}\n\n'),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ];

    for (final reply in replies) {
      final http = _QueuedAdapter([reply]);
      var executions = 0;
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
              tools: _localToolRuntime(
                execute: (_) async {
                  executions++;
                  return const DirectToolResult(text: 'sunny');
                },
              ),
            ),
          )
          .events
          .toList();

      expect(executions, 0);
      expect(events.whereType<DirectToolCallStarted>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      expect(events.whereType<DirectStreamError>(), hasLength(1));
      expect(http.requests, hasLength(1));
    }
  });

  test('OpenAI Chat bounds streamed tool call identities', () async {
    final fragment = 'x' * 300;
    final replies = [
      _Reply.stream([
        for (var index = 0; index < 2; index++)
          utf8.encode(
            'data: ${jsonEncode({
              'choices': [
                {
                  'delta': {
                    'tool_calls': [
                      {
                        'index': 0,
                        'id': fragment,
                        'function': {'name': index == 0 ? 'mcp_deadbeef_weather' : null},
                      },
                    ],
                  },
                },
              ],
            })}\n\n',
          ),
      ], contentType: 'text/event-stream'),
      _Reply.json({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'tool_calls': [
                {
                  'id': 'call-1',
                  'function': {'name': 'é' * 33, 'arguments': '{}'},
                },
              ],
            },
          },
        ],
      }),
    ];

    for (final reply in replies) {
      final http = _QueuedAdapter([reply]);
      var executions = 0;
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'model',
              messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
              tools: _localToolRuntime(
                execute: (_) async {
                  executions++;
                  return const DirectToolResult(text: 'sunny');
                },
              ),
            ),
          )
          .events
          .toList();

      expect(executions, 0);
      expect(events.whereType<DirectToolCallStarted>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      expect(events.whereType<DirectStreamError>(), hasLength(1));
      expect(http.requests, hasLength(1));
    }
  });

  test('OpenAI Chat denies a pending approval after its timeout', () async {
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'content': '',
              'tool_calls': [
                {
                  'id': 'call-1',
                  'type': 'function',
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': '{"city":"Paris"}',
                  },
                },
              ],
            },
          },
        ],
      }),
      _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'I did not run it.'},
          },
        ],
      }),
    ]);
    final pendingDecision = Completer<DirectToolApprovalDecision>();
    var executions = 0;
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      toolApprovalTimeout: const Duration(milliseconds: 5),
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              approvalDecision: pendingDecision.future,
              execute: (_) async {
                executions++;
                return const DirectToolResult(text: 'unexpected');
              },
            ),
          ),
        )
        .events
        .toList();

    expect(executions, 0);
    expect(
      events.whereType<DirectMcpApprovalResolved>().single.decision,
      DirectToolApprovalDecision.deny,
    );
    expect(events.whereType<DirectToolCallCompleted>().single.isError, isTrue);
    expect(
      events.whereType<DirectContentDelta>().single.content,
      'I did not run it.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = secondRequest['messages'] as List;
    expect(
      (messages.last as Map)['content'],
      'The user denied this tool call.',
    );
  });

  test(
    'OpenAI Chat cancellation interrupts a pending local approval',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'message': {
                'role': 'assistant',
                'content': '',
                'tool_calls': [
                  {
                    'id': 'call-1',
                    'type': 'function',
                    'function': {
                      'name': 'mcp_deadbeef_weather',
                      'arguments': '{}',
                    },
                  },
                ],
              },
            },
          ],
        }),
      ]);
      final pendingDecision = Completer<DirectToolApprovalDecision>();
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final run = adapter.startCompletion(
        _openAiProfile(),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
          tools: _localToolRuntime(approvalDecision: pendingDecision.future),
        ),
      );
      final approvalRequested = Completer<void>();
      final streamDone = Completer<void>();
      final events = <DirectStreamEvent>[];
      final subscription = run.events.listen((event) {
        events.add(event);
        if (event is DirectMcpApprovalRequested &&
            !approvalRequested.isCompleted) {
          approvalRequested.complete();
        }
      }, onDone: streamDone.complete);
      addTearDown(subscription.cancel);

      await approvalRequested.future.timeout(const Duration(seconds: 1));
      await run.cancel().timeout(const Duration(seconds: 1));
      await streamDone.future.timeout(const Duration(seconds: 1));

      expect(run.isCancelled, isTrue);
      expect(pendingDecision.isCompleted, isFalse);
      expect(events.whereType<DirectMcpApprovalRequested>(), hasLength(1));
      expect(events.whereType<DirectToolCallStarted>(), isEmpty);
      expect(events.whereType<DirectToolCallCompleted>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), isEmpty);
      expect(http.requests, hasLength(1));
    },
  );

  test('Ollama denial becomes a tool result without execution', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'model',
            'message': {
              'role': 'assistant',
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': {'city': 'Paris'},
                  },
                },
              ],
            },
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'model',
            'message': {'role': 'assistant', 'content': 'I did not run it.'},
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    var executions = 0;
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              decision: DirectToolApprovalDecision.deny,
              execute: (_) async {
                executions++;
                return const DirectToolResult(text: 'unexpected');
              },
            ),
          ),
        )
        .events
        .toList();

    expect(executions, 0);
    expect(events.whereType<DirectToolCallStarted>(), isEmpty);
    expect(events.whereType<DirectToolCallCompleted>().single.isError, isTrue);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'Ollama executes an automatic remembered approval without prompting',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            '${jsonEncode({
              'model': 'model',
              'message': {
                'role': 'assistant',
                'content': '',
                'tool_calls': [
                  {
                    'function': {
                      'name': 'mcp_deadbeef_weather',
                      'arguments': {'city': 'Paris'},
                    },
                  },
                ],
              },
              'done': true,
            })}\n',
          ),
        ], contentType: 'application/x-ndjson'),
        _Reply.stream([
          utf8.encode(
            '${jsonEncode({
              'model': 'model',
              'message': {'role': 'assistant', 'content': 'It is sunny.'},
              'done': true,
            })}\n',
          ),
        ], contentType: 'application/x-ndjson'),
      ]);
      final events =
          await OllamaAdapter(
                dioFactory: (_) => _dio(http),
                closeClients: false,
              )
              .startCompletion(
                _ollamaProfile(),
                DirectCompletionRequest(
                  remoteModelId: 'model',
                  messages: [
                    DirectChatMessage.text(role: 'user', text: 'weather'),
                  ],
                  tools: _localToolRuntime(
                    decision: DirectToolApprovalDecision.allowAlways,
                    requiresUserDecision: false,
                  ),
                ),
              )
              .events
              .toList();

      expect(events.whereType<DirectMcpApprovalRequested>(), isEmpty);
      expect(
        events.whereType<DirectMcpApprovalResolved>().single.decision,
        DirectToolApprovalDecision.allowAlways,
      );
      expect(events.whereType<DirectToolCallCompleted>(), hasLength(1));
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('Ollama denies a pending approval after its timeout', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'model',
            'message': {
              'role': 'assistant',
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': {'city': 'Paris'},
                  },
                },
              ],
            },
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'model',
            'message': {'role': 'assistant', 'content': 'I did not run it.'},
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final pendingDecision = Completer<DirectToolApprovalDecision>();
    var executions = 0;
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
      toolApprovalTimeout: const Duration(milliseconds: 5),
    );

    final events = await adapter
        .startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              approvalDecision: pendingDecision.future,
              execute: (_) async {
                executions++;
                return const DirectToolResult(text: 'unexpected');
              },
            ),
          ),
        )
        .events
        .toList();

    expect(executions, 0);
    expect(
      events.whereType<DirectMcpApprovalResolved>().single.decision,
      DirectToolApprovalDecision.deny,
    );
    expect(events.whereType<DirectToolCallCompleted>().single.isError, isTrue);
    expect(
      events.whereType<DirectContentDelta>().single.content,
      'I did not run it.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = secondRequest['messages'] as List;
    expect(
      (messages.last as Map)['content'],
      'The user denied this tool call.',
    );
  });

  test('Ollama cancellation interrupts a pending local approval', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'model',
            'message': {
              'role': 'assistant',
              'content': '',
              'tool_calls': [
                {
                  'function': {'name': 'mcp_deadbeef_weather', 'arguments': <String, dynamic>{}},
                },
              ],
            },
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final pendingDecision = Completer<DirectToolApprovalDecision>();
    final run =
        OllamaAdapter(
          dioFactory: (_) => _dio(http),
          closeClients: false,
        ).startCompletion(
          _ollamaProfile(),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(approvalDecision: pendingDecision.future),
          ),
        );
    final approvalRequested = Completer<void>();
    final events = <DirectStreamEvent>[];
    final subscription = run.events.listen((event) {
      events.add(event);
      if (event is DirectMcpApprovalRequested &&
          !approvalRequested.isCompleted) {
        approvalRequested.complete();
      }
    });
    addTearDown(subscription.cancel);

    await approvalRequested.future.timeout(const Duration(seconds: 1));
    await run.cancel().timeout(const Duration(seconds: 1));

    expect(events.whereType<DirectToolCallStarted>(), isEmpty);
    expect(events.whereType<DirectToolCallCompleted>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), isEmpty);
    expect(http.requests, hasLength(1));
  });

  test('Ollama Cloud runs a bounded native web-search agent loop', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'gpt-oss:120b',
            'message': {
              'role': 'assistant',
              'thinking': 'I should search.',
              'content': '',
              'tool_calls': [
                {
                  'function': {
                    'name': 'web_search',
                    'arguments': {'query': 'Ollama Cloud documentation', 'max_results': 2},
                  },
                },
              ],
            },
            'done': true,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
      _Reply.json({
        'results': [
          {
            'title': 'Ollama Cloud',
            'url': 'https://docs.ollama.com/cloud',
            'content': 'Cloud models run remotely.',
          },
        ],
      }),
      _Reply.stream([
        utf8.encode(
          '${jsonEncode({
            'model': 'gpt-oss:120b',
            'message': {'role': 'assistant', 'content': 'Cloud models run remotely.'},
            'done': true,
            'prompt_eval_count': 12,
            'eval_count': 5,
          })}\n',
        ),
      ], contentType: 'application/x-ndjson'),
    ]);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(
        baseUrl: 'https://ollama.com',
        ollamaThinkingByModel: const {'gpt-oss:120b': 'medium'},
      ),
      DirectCompletionRequest(
        remoteModelId: 'gpt-oss:120b',
        messages: [DirectChatMessage.text(role: 'user', text: 'Research this')],
        enableWebSearch: true,
      ),
    );

    final events = await run.events.toList();
    await run.done;

    expect(http.requests.map((request) => request.path), [
      'api/chat',
      'api/web_search',
      'api/chat',
    ]);
    final firstChat = http.requests.first.data as Map<String, dynamic>;
    expect(firstChat['think'], 'medium');
    expect(firstChat['tools'], isA<List>());
    final secondChat = http.requests.last.data as Map<String, dynamic>;
    final replayMessages = secondChat['messages'] as List;
    expect(
      replayMessages.whereType<Map>().map((message) => message['role']),
      containsAllInOrder(['user', 'assistant', 'tool']),
    );
    expect(events.whereType<DirectToolCallStarted>(), hasLength(1));
    final completed = events.whereType<DirectToolCallCompleted>().single;
    expect(completed.name, 'web_search');
    expect(completed.isError, isFalse);
    expect(
      events.whereType<DirectContentDelta>().last.content,
      'Cloud models run remotely.',
    );
    expect(events.whereType<DirectStreamError>(), isEmpty);
    expect(events.whereType<DirectStreamDone>(), hasLength(1));
  });

  test(
    'Ollama Cloud fetches only exact URLs returned by its current search',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'results': [
            {
              'title': 'Ollama Cloud',
              'url': 'https://docs.ollama.com/cloud#models',
              'content': 'Cloud models run remotely.',
            },
            {
              'title': 'Private service',
              'url': 'http://127.0.0.1/private',
              'content': 'Must not become fetchable.',
            },
          ],
        }),
        _Reply.json({
          'title': 'Ollama Cloud',
          'content': 'Full documentation.',
          'links': <String>[],
        }),
      ]);
      final dio = _dio(http);
      final session = OllamaCloudToolSession();
      final cancelToken = CancelToken();

      expect(
        normalizeOllamaCloudPublicWebUrl(
          'https://docs.ollama.com/cloud#models',
        ),
        'https://docs.ollama.com/cloud',
      );
      for (final privateUrl in const [
        'http://localhost./private',
        'http://service.localhost./private',
        'http://127.0.0.1./private',
        'http://[::1]/private',
      ]) {
        expect(
          () => normalizeOllamaCloudPublicWebUrl(privateUrl),
          throwsFormatException,
        );
      }
      final search = await session.execute(
        dio: dio,
        name: 'web_search',
        arguments: const {'query': 'Ollama Cloud documentation'},
        cancelToken: cancelToken,
      );
      final tamperedFetch = await session.execute(
        dio: dio,
        name: 'web_fetch',
        arguments: const {
          'url': 'https://docs.ollama.com/cloud?chat_secret=leak',
        },
        cancelToken: cancelToken,
      );
      final allowedFetch = await session.execute(
        dio: dio,
        name: 'web_fetch',
        arguments: const {'url': 'https://docs.ollama.com/cloud'},
        cancelToken: cancelToken,
      );

      expect(search.isError, isFalse);
      expect(
        ((search.value as Map<String, dynamic>)['results'] as List),
        hasLength(1),
      );
      expect(tamperedFetch.isError, isTrue);
      expect(
        tamperedFetch.toolMessageContent,
        contains('exact URL returned by the current web search'),
      );
      expect(allowedFetch.isError, isFalse);
      expect(http.requests.map((request) => request.path), [
        'api/web_search',
        'api/web_fetch',
      ]);
      expect(
        (http.requests.last.data as Map<String, dynamic>)['url'],
        'https://docs.ollama.com/cloud',
      );
    },
  );

  test('self-hosted Ollama rejects the Cloud web-search capability', () async {
    final http = _QueuedAdapter(const []);
    final adapter = OllamaAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );
    final run = adapter.startCompletion(
      _ollamaProfile(),
      DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
        enableWebSearch: true,
      ),
    );

    final events = await run.events.toList();

    expect(http.requests, isEmpty);
    expect(
      events.whereType<DirectStreamError>().single.message,
      'Ollama web search requires an Ollama Cloud connection.',
    );
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'Ollama rejects image generation and PDF parts before dispatch',
    () async {
      for (final request in <DirectCompletionRequest>[
        DirectCompletionRequest(
          remoteModelId: 'model',
          enableImageGeneration: true,
          messages: [DirectChatMessage.text(role: 'user', text: 'draw')],
        ),
        DirectCompletionRequest(
          remoteModelId: 'model',
          messages: [
            DirectChatMessage(
              role: 'user',
              parts: const [
                DirectFilePart(
                  filename: 'brief.pdf',
                  dataUrl: 'data:application/pdf;base64,JVBERi0=',
                ),
              ],
            ),
          ],
        ),
      ]) {
        final http = _QueuedAdapter(const []);
        final adapter = OllamaAdapter(
          dioFactory: (_) => _dio(http),
          closeClients: false,
        );

        final events = await adapter
            .startCompletion(_ollamaProfile(), request)
            .events
            .toList();

        expect(http.requests, isEmpty);
        expect(
          events.whereType<DirectStreamError>().single.message,
          'This Ollama connection does not support that Direct capability.',
        );
      }
    },
  );

  test('OpenAI adapter keeps malformed Responses events strict', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: {"type":"response.output_text.delta","delta":42}\n\n',
        ),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(openAiApiMode: DirectOpenAiApiMode.responses),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectStreamError>(), hasLength(1));
    expect(events.whereType<DirectStreamDone>(), isEmpty);
  });

  test(
    'OpenAI adapter parses streamed Mistral ThinkChunk content arrays',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'content': [
                      {
                        'type': 'thinking',
                        'thinking': [
                          {'type': 'text', 'text': 'Step 1. '},
                        ],
                      },
                    ],
                  },
                },
              ],
            })}\n\n'
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'content': [
                      {
                        'type': 'thinking',
                        'thinking': [
                          {'type': 'text', 'text': 'Step 2.'},
                        ],
                        'closed': true,
                      },
                      {'type': 'text', 'text': 'Answer: '},
                    ],
                  },
                },
              ],
            })}\n\n'
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': '391.'},
                },
              ],
            })}\n\n'
            'data: [DONE]\n\n',
          ),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'mistral-large-4',
              messages: [
                DirectChatMessage.text(role: 'user', text: '17 * 23?'),
              ],
            ),
          )
          .events
          .toList();

      expect(
        events.whereType<DirectReasoningDelta>().map((e) => e.content).join(),
        'Step 1. Step 2.',
      );
      expect(
        events.whereType<DirectContentDelta>().map((e) => e.content).join(),
        'Answer: 391.',
      );
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'OpenAI adapter parses non-streaming Mistral ThinkChunk payloads',
    () async {
      final http = _QueuedAdapter([
        _Reply.json({
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': [
                  {
                    'type': 'thinking',
                    'thinking': [
                      {'type': 'text', 'text': 'Working it out.'},
                    ],
                    'closed': true,
                  },
                  {'type': 'text', 'text': 'Done.'},
                ],
              },
            },
          ],
        }),
        _Reply.json({
          'choices': [
            {
              'index': 0,
              'message': {
                'role': 'assistant',
                'content': [
                  {
                    'type': 'thinking',
                    'thinking': [
                      {'type': 'text', 'text': 'Thinking only.'},
                    ],
                  },
                ],
              },
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final request = DirectCompletionRequest(
        remoteModelId: 'mistral-large-4',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      );

      final mixed = await adapter
          .startCompletion(_openAiProfile(), request)
          .events
          .toList();
      expect(
        mixed.whereType<DirectReasoningDelta>().single.content,
        'Working it out.',
      );
      expect(mixed.whereType<DirectContentDelta>().single.content, 'Done.');
      expect(mixed.whereType<DirectStreamError>(), isEmpty);
      expect(mixed.whereType<DirectStreamDone>(), hasLength(1));

      final thinkingOnly = await adapter
          .startCompletion(_openAiProfile(), request)
          .events
          .toList();
      expect(
        thinkingOnly.whereType<DirectReasoningDelta>().single.content,
        'Thinking only.',
      );
      expect(thinkingOnly.whereType<DirectContentDelta>(), isEmpty);
      expect(thinkingOnly.whereType<DirectStreamError>(), isEmpty);
      expect(thinkingOnly.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test(
    'OpenAI adapter tolerates empty and non-text structured content chunks',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'content': const [],
                    'reasoning': [
                      {'type': 'text', 'text': 'trace'},
                    ],
                    'reasoning_content': const [],
                  },
                },
              ],
            })}\n\n'
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {
                    'content': [
                      {
                        'type': 'reference',
                        'reference_ids': [1],
                      },
                    ],
                  },
                },
              ],
            })}\n\n'
            'data: ${jsonEncode({
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'Final.'},
                },
              ],
            })}\n\n'
            'data: [DONE]\n\n',
          ),
        ], contentType: 'text/event-stream'),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );

      final events = await adapter
          .startCompletion(
            _openAiProfile(),
            DirectCompletionRequest(
              remoteModelId: 'mistral-large-4',
              messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
            ),
          )
          .events
          .toList();

      expect(events.whereType<DirectReasoningDelta>().single.content, 'trace');
      expect(events.whereType<DirectContentDelta>().single.content, 'Final.');
      expect(events.whereType<DirectStreamError>(), isEmpty);
      expect(events.whereType<DirectStreamDone>(), hasLength(1));
    },
  );

  test('OpenAI Chat tool loop replays raw ThinkChunk blocks in content without reasoning_content', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'content': [
                    {
                      'type': 'thinking',
                      'thinking': [
                        {'type': 'text', 'text': 'Need to '},
                      ],
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'content': [
                    {
                      'type': 'thinking',
                      'thinking': [
                        {'type': 'text', 'text': 'check weather.'},
                      ],
                      'closed': true,
                    },
                    {'type': 'text', 'text': 'Checking now.'},
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_1',
                      'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"Paris"}'},
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'Sunny in Paris.'},
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'mistral-large-4',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              decision: DirectToolApprovalDecision.allowSession,
              requiresUserDecision: false,
            ),
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectReasoningDelta>().map((e) => e.content).join(),
      'Need to check weather.',
    );
    expect(
      events.whereType<DirectContentDelta>().map((e) => e.content).join(),
      'Checking now.Sunny in Paris.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));

    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = (secondRequest['messages'] as List)
        .cast<Map<String, dynamic>>();
    final assistant = messages.firstWhere((m) => m['role'] == 'assistant');
    expect(assistant.containsKey('reasoning_content'), isFalse);
    expect(assistant['content'], [
      {
        'type': 'thinking',
        'thinking': [
          {'type': 'text', 'text': 'Need to check weather.'},
        ],
        'closed': true,
      },
      {'type': 'text', 'text': 'Checking now.'},
    ]);
  });

  test('OpenAI Chat tool loop preserves interleaved text and ThinkChunk order on replay', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'First, '},
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'content': [
                    {
                      'type': 'thinking',
                      'thinking': [
                        {'type': 'text', 'text': 'check Paris.'},
                      ],
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'looking it up.'},
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'content': [
                    {
                      'type': 'thinking',
                      'thinking': [
                        {'type': 'text', 'text': 'Second thought.'},
                      ],
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_1',
                      'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"Paris"}'},
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'Sunny.'},
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'mistral-large-4',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              decision: DirectToolApprovalDecision.allowSession,
              requiresUserDecision: false,
            ),
          ),
        )
        .events
        .toList();

    expect(events.whereType<DirectStreamDone>(), hasLength(1));
    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = (secondRequest['messages'] as List)
        .cast<Map<String, dynamic>>();
    final assistant = messages.firstWhere((m) => m['role'] == 'assistant');
    expect(assistant.containsKey('reasoning_content'), isFalse);
    expect(assistant['content'], [
      {'type': 'text', 'text': 'First, '},
      {
        'type': 'thinking',
        'thinking': [
          {'type': 'text', 'text': 'check Paris.'},
        ],
      },
      {'type': 'text', 'text': 'looking it up.'},
      {
        'type': 'thinking',
        'thinking': [
          {'type': 'text', 'text': 'Second thought.'},
        ],
      },
    ]);
  });

  test('OpenAI Chat JSON tool round replays raw ThinkChunk blocks without text or reasoning_content', () async {
    final rawThinkChunk = {
      'type': 'thinking',
      'thinking': [
        {'type': 'text', 'text': 'Call the weather tool.'},
      ],
      'closed': true,
    };
    final http = _QueuedAdapter([
      _Reply.json({
        'choices': [
          {
            'message': {
              'role': 'assistant',
              'content': [rawThinkChunk],
              'tool_calls': [
                {
                  'id': 'call-1',
                  'type': 'function',
                  'function': {
                    'name': 'mcp_deadbeef_weather',
                    'arguments': '{"city":"Paris"}',
                  },
                },
              ],
            },
          },
        ],
      }),
      _Reply.json({
        'choices': [
          {
            'message': {'role': 'assistant', 'content': 'Sunny.'},
          },
        ],
      }),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'mistral-large-4',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              decision: DirectToolApprovalDecision.allowSession,
              requiresUserDecision: false,
            ),
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectReasoningDelta>().single.content,
      'Call the weather tool.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));

    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = (secondRequest['messages'] as List)
        .cast<Map<String, dynamic>>();
    final assistant = messages.firstWhere((m) => m['role'] == 'assistant');
    expect(assistant.containsKey('reasoning_content'), isFalse);
    expect(assistant['content'], [rawThinkChunk]);
  });

  test('OpenAI Chat tool loop preserves reasoning_content replay for non-ThinkChunk providers', () async {
    final http = _QueuedAdapter([
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {
                  'reasoning_content': 'Plan the tool call.',
                  'tool_calls': [
                    {
                      'index': 0,
                      'id': 'call_1',
                      'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{"city":"Paris"}'},
                    },
                  ],
                },
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
      _Reply.stream([
        utf8.encode(
          'data: ${jsonEncode({
            'choices': [
              {
                'delta': {'content': 'Sunny.'},
              },
            ],
          })}\n\n',
        ),
        utf8.encode('data: [DONE]\n\n'),
      ], contentType: 'text/event-stream'),
    ]);
    final adapter = OpenAiCompatibleAdapter(
      dioFactory: (_) => _dio(http),
      closeClients: false,
    );

    final events = await adapter
        .startCompletion(
          _openAiProfile(),
          DirectCompletionRequest(
            remoteModelId: 'deepseek-reasoner',
            messages: [DirectChatMessage.text(role: 'user', text: 'weather')],
            tools: _localToolRuntime(
              decision: DirectToolApprovalDecision.allowSession,
              requiresUserDecision: false,
            ),
          ),
        )
        .events
        .toList();

    expect(
      events.whereType<DirectReasoningDelta>().single.content,
      'Plan the tool call.',
    );
    expect(events.whereType<DirectStreamDone>(), hasLength(1));

    final secondRequest = http.requests.last.data as Map<String, dynamic>;
    final messages = (secondRequest['messages'] as List)
        .cast<Map<String, dynamic>>();
    final assistant = messages.firstWhere((m) => m['role'] == 'assistant');
    expect(assistant['reasoning_content'], 'Plan the tool call.');
    expect(assistant['content'], '');
  });

  test(
    'OpenAI adapter wraps malformed Chat payloads as invalid response errors',
    () async {
      final http = _QueuedAdapter([
        _Reply.stream([
          utf8.encode(
            'data: ${jsonEncode({
              'id': 12345,
              'choices': [
                {
                  'index': 0,
                  'delta': {'content': 'hello'},
                },
              ],
            })}\n\n',
          ),
        ], contentType: 'text/event-stream'),
        _Reply.json({
          'id': 12345,
          'choices': [
            {
              'index': 0,
              'message': {'role': 'assistant', 'content': 'hello'},
            },
          ],
        }),
      ]);
      final adapter = OpenAiCompatibleAdapter(
        dioFactory: (_) => _dio(http),
        closeClients: false,
      );
      final request = DirectCompletionRequest(
        remoteModelId: 'model',
        messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
      );

      final streamEvents = await adapter
          .startCompletion(_openAiProfile(), request)
          .events
          .toList();
      expect(
        streamEvents.whereType<DirectStreamError>().single.message,
        'The provider returned an invalid response.',
      );

      final jsonEvents = await adapter
          .startCompletion(_openAiProfile(), request)
          .events
          .toList();
      expect(
        jsonEvents.whereType<DirectStreamError>().single.message,
        'The provider returned an invalid response.',
      );
    },
  );
}

DirectToolRuntime _localToolRuntime({
  DirectToolApprovalDecision decision = DirectToolApprovalDecision.allowOnce,
  Future<DirectToolApprovalDecision>? approvalDecision,
  bool requiresUserDecision = true,
  Future<DirectToolResult> Function(Map<String, dynamic> arguments)? execute,
}) => DirectToolRuntime(
  definitions: [
    DirectToolDefinition(
      name: 'mcp_deadbeef_weather',
      serverId: 'home',
      serverName: 'Home server',
      remoteName: 'weather',
      displayName: 'Weather',
      description: 'Looks up weather.',
      approvalFingerprint: 'a' * 64,
      inputSchema: const {
        'type': 'object',
        'properties': {
          'city': {'type': 'string'},
        },
      },
    ),
  ],
  requestApproval: (callId, definition, arguments) => DirectToolApprovalHandle(
    request: DirectToolApprovalRequest(
      id: 'approval-$callId',
      serverName: definition.serverName,
      toolName: definition.displayName,
      callId: callId,
      argumentsJson: jsonEncode(arguments),
    ),
    decision: approvalDecision ?? Future.value(decision),
    requiresUserDecision: requiresUserDecision,
  ),
  execute: (name, arguments) =>
      execute?.call(arguments) ??
      Future.value(const DirectToolResult(text: 'sunny')),
);

Map<String, dynamic> _responsesPayload({
  required String id,
  required List<Map<String, dynamic>> output,
  Map<String, dynamic>? usage,
}) => <String, dynamic>{
  'id': id,
  'object': 'response',
  'created_at': 1,
  'status': 'completed',
  'output': output,
  'usage': ?usage,
};

Map<String, dynamic> _responsesCompleted(Map<String, dynamic> response) =>
    <String, dynamic>{'type': 'response.completed', 'response': response};

Map<String, dynamic> _responsesFunctionCall({
  required String id,
  required String callId,
  String name = 'mcp_deadbeef_weather',
  String arguments = '{}',
}) => <String, dynamic>{
  'type': 'function_call',
  'id': id,
  'call_id': callId,
  'name': name,
  'arguments': arguments,
  'status': 'completed',
};

Map<String, dynamic> _responsesMessage(String id, String text) =>
    <String, dynamic>{
      'type': 'message',
      'id': id,
      'role': 'assistant',
      'status': 'completed',
      'content': [
        {'type': 'output_text', 'text': text},
      ],
    };

Map<String, dynamic> _chatToolCallPayload(String callId) => {
  'choices': [
    {
      'message': {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          {
            'id': callId,
            'type': 'function',
            'function': {'name': 'mcp_deadbeef_weather', 'arguments': '{}'},
          },
        ],
      },
    },
  ],
};

Map<String, dynamic> _chatAnswerPayload(String text) => {
  'choices': [
    {
      'message': {'role': 'assistant', 'content': text},
    },
  ],
};

_Reply _ollamaToolCallReply({int count = 1}) => _Reply.stream([
  utf8.encode(
    '${jsonEncode({
      'model': 'model',
      'message': {
        'role': 'assistant',
        'content': '',
        'tool_calls': [
          for (var index = 0; index < count; index++) {
              'function': {'name': 'mcp_deadbeef_weather', 'arguments': <String, dynamic>{}},
            },
        ],
      },
      'done': true,
    })}\n',
  ),
], contentType: 'application/x-ndjson');

_Reply _ollamaAnswerReply(String text) => _Reply.stream([
  utf8.encode(
    '${jsonEncode({
      'model': 'model',
      'message': {'role': 'assistant', 'content': text},
      'done': true,
    })}\n',
  ),
], contentType: 'application/x-ndjson');

_Reply _responsesStream(Iterable<Map<String, dynamic>> events) => _Reply.stream(
  [utf8.encode(events.map((event) => 'data: ${jsonEncode(event)}\n\n').join())],
  contentType: 'text/event-stream',
);

DirectConnectionProfile _openAiProfile({
  String baseUrl = 'https://api.test/v1',
  List<String> manualModelIds = const [],
  DirectOpenAiApiMode openAiApiMode = DirectOpenAiApiMode.chatCompletions,
  DirectApiKeyAuthMode apiKeyAuthMode = DirectApiKeyAuthMode.bearer,
  String? apiVersion,
  String apiKey = 'secret',
  Map<String, String> customHeaders = const {},
}) => DirectConnectionProfile(
  id: 'openai-one',
  name: 'OpenAI compatible',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: baseUrl,
  apiKey: apiKey,
  customHeaders: customHeaders,
  manualModelIds: manualModelIds,
  openAiApiMode: openAiApiMode,
  apiKeyAuthMode: apiKeyAuthMode,
  apiVersion: apiVersion,
);

DirectConnectionProfile _ollamaProfile({
  String baseUrl = 'http://localhost:11434',
  List<String> manualModelIds = const [],
  String? apiKey,
  Map<String, String> customHeaders = const {},
  Map<String, String> ollamaKeepAliveByModel = const {},
  Map<String, String> ollamaThinkingByModel = const {},
}) => DirectConnectionProfile(
  id: 'ollama-one',
  name: 'Ollama',
  adapterKey: kOllamaAdapterKey,
  baseUrl: baseUrl,
  apiKey: apiKey,
  customHeaders: customHeaders,
  manualModelIds: manualModelIds,
  ollamaKeepAliveByModel: ollamaKeepAliveByModel,
  ollamaThinkingByModel: ollamaThinkingByModel,
);

Dio _dio(HttpClientAdapter adapter) {
  final dio = Dio();
  dio.httpClientAdapter = adapter;
  return dio;
}

final class _CountingPostDio extends DioForNative {
  _CountingPostDio(HttpClientAdapter adapter) {
    httpClientAdapter = adapter;
  }

  int postCount = 0;

  @override
  Future<Response<T>> post<T>(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onSendProgress,
    ProgressCallback? onReceiveProgress,
  }) {
    postCount += 1;
    return super.post<T>(
      path,
      data: data,
      queryParameters: queryParameters,
      options: options,
      cancelToken: cancelToken,
      onSendProgress: onSendProgress,
      onReceiveProgress: onReceiveProgress,
    );
  }
}

final class _QueuedAdapter implements HttpClientAdapter {
  _QueuedAdapter(this._replies);

  final List<_Reply> _replies;
  final List<RequestOptions> requests = [];
  int _activeShowRequests = 0;
  int maxConcurrentShowRequests = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (_replies.isEmpty) throw StateError('No fake response remains.');
    final reply = _replies.removeAt(0);
    final isShowRequest = options.path == 'api/show';
    if (isShowRequest) {
      _activeShowRequests++;
      if (_activeShowRequests > maxConcurrentShowRequests) {
        maxConcurrentShowRequests = _activeShowRequests;
      }
    }
    try {
      if (reply.delay > Duration.zero) await Future<void>.delayed(reply.delay);
      return reply.toBody();
    } finally {
      if (isShowRequest) _activeShowRequests--;
    }
  }

  @override
  void close({bool force = false}) {}
}

final class _NeverEndingStreamAdapter implements HttpClientAdapter {
  _NeverEndingStreamAdapter(this.chunk, {required this.contentType, this.next});

  final List<int> chunk;
  final String contentType;
  final _Reply? next;
  final Completer<void> sourceCancelled = Completer<void>();
  final Completer<void> transportCancelled = Completer<void>();
  int requestCount = 0;
  bool secondStartedAfterTransportCancel = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    if (requestCount > 1) {
      secondStartedAfterTransportCancel = transportCancelled.isCompleted;
      return next!.toBody();
    }
    if (cancelFuture != null) {
      unawaited(
        cancelFuture.then((_) {
          if (!transportCancelled.isCompleted) transportCancelled.complete();
        }),
      );
    }
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(
      onListen: () => controller.add(Uint8List.fromList(chunk)),
      onCancel: () {
        if (!sourceCancelled.isCompleted) sourceCancelled.complete();
      },
    );
    return ResponseBody(
      controller.stream,
      200,
      headers: {
        'content-type': [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _HeartbeatAdapter implements HttpClientAdapter {
  _HeartbeatAdapter(this.chunk, {required this.contentType});

  final List<int> chunk;
  final String contentType;
  bool sourceCancelled = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    late Timer timer;
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(
      onListen: () {
        timer = Timer.periodic(
          const Duration(milliseconds: 2),
          (_) => controller.add(Uint8List.fromList(chunk)),
        );
      },
      onCancel: () {
        sourceCancelled = true;
        timer.cancel();
      },
    );
    return ResponseBody(
      controller.stream,
      200,
      headers: {
        'content-type': [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _NeverCompletingCancelAdapter implements HttpClientAdapter {
  _NeverCompletingCancelAdapter(this.chunk, {required this.contentType});

  final List<int> chunk;
  final String contentType;
  final Completer<void> cancellationStarted = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    late Timer timer;
    late final StreamController<Uint8List> controller;
    controller = StreamController<Uint8List>(
      onListen: () {
        timer = Timer.periodic(
          const Duration(milliseconds: 2),
          (_) => controller.add(Uint8List.fromList(chunk)),
        );
      },
      onCancel: () {
        timer.cancel();
        if (!cancellationStarted.isCompleted) cancellationStarted.complete();
        return Completer<void>().future;
      },
    );
    return ResponseBody(
      controller.stream,
      200,
      headers: {
        'content-type': [contentType],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _ThrowingAdapter implements HttpClientAdapter {
  _ThrowingAdapter(this.error);

  final Object error;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    throw error;
  }

  @override
  void close({bool force = false}) {}
}

final class _ForeignStackAdapter implements HttpClientAdapter {
  _ForeignStackAdapter({required this.error, required this.stackTrace});

  final Object error;
  final StackTrace stackTrace;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    return ResponseBody(
      Stream<Uint8List>.error(error, stackTrace),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _Reply {
  const _Reply(this.chunks, this.contentType, this.statusCode, this.delay);

  factory _Reply.json(
    Map<String, dynamic> value, {
    int statusCode = 200,
    Duration delay = Duration.zero,
  }) => _Reply(
    [utf8.encode(jsonEncode(value))],
    'application/json; charset=utf-8',
    statusCode,
    delay,
  );

  factory _Reply.stream(
    List<List<int>> chunks, {
    required String contentType,
    int statusCode = 200,
    Duration delay = Duration.zero,
  }) => _Reply(chunks, contentType, statusCode, delay);

  final List<List<int>> chunks;
  final String contentType;
  final int statusCode;
  final Duration delay;

  ResponseBody toBody() => ResponseBody(
    Stream<Uint8List>.fromIterable([
      for (final chunk in chunks) Uint8List.fromList(chunk),
    ]),
    statusCode,
    headers: {
      'content-type': [contentType],
    },
  );
}
