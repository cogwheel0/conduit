import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/openai_compatible_adapter.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  for (final baseUrl in [kMiniMaxApiBaseUrl, kMiniMaxCnApiBaseUrl]) {
    test(
      '$baseUrl discovers Flash first and preserves manual legacy IDs',
      () async {
        final transport = _Transport([]);
        final adapter = _adapter(transport);
        final models = await adapter.listModels(_profile(baseUrl));
        check(models.map((model) => model.id)).deepEquals(kMiniMaxModelIds);
        final saved = await adapter.listModels(
          _profile(baseUrl)
              .copyWith(manualModelIds: ['MiniMax-M2.7', 'custom']),
        );
        check(saved.map((model) => model.id))
            .deepEquals(['MiniMax-M2.7', 'custom']);
        check(transport.requests).isEmpty();
      },
    );

    test('$baseUrl sends M4 to its regional chat endpoint', () async {
      final transport = _Transport([_completion]);
      final events = await _run(
        transport,
        _profile(baseUrl),
        model: 'MiniMax-M4',
      );
      check(events.whereType<DirectStreamError>()).isEmpty();
      final request = transport.requests.single;
      check(request.uri.toString()).equals('$baseUrl/chat/completions');
      check(_body(request)['model']).equals('MiniMax-M4');
    });
  }

  test('native Flash sends images and assistant reasoning unchanged', () async {
    final transport = _Transport([_completion]);
    final events = await _run(
      transport,
      _profile(kMiniMaxApiBaseUrl),
      parameters: const {'reasoning_effort': 'max'},
    );
    check(events.whereType<DirectStreamError>()).isEmpty();
    final body = _body(transport.requests.single);
    check(body['model']).equals('MiniMax-M3.1-Flash');
    check(body['reasoning_effort']).equals('max');
    check(body.containsKey('service_tier')).isFalse();
    final messages = body['messages'] as List;
    check(messages[0]['reasoning_content']).equals('Keep this reasoning');
    check(messages[1]['content'][1]['image_url']['url']).equals(_image);
  });

  for (final effort in ['low', 'medium', 'high', 'xhigh', 'max']) {
    test('native Flash permits effort $effort', () async {
      final transport = _Transport([_completion]);
      final events = await _run(
        transport,
        _profile(kMiniMaxApiBaseUrl),
        parameters: {
          'reasoning_effort': effort,
          'thinking': {'type': 'adaptive'},
        },
      );
      check(events.whereType<DirectStreamError>()).isEmpty();
      check(_body(transport.requests.single)['reasoning_effort'])
          .equals(effort);
    });
  }

  for (final (url, model, parameters) in [
    for (final control in <Map<String, dynamic>>[
      {'reasoning_effort': 'none'},
      {
        'thinking': {'type': 'disabled'},
      },
      {'reasoning_split': false},
      {'service_tier': 'priority'},
    ])
      (kMiniMaxApiBaseUrl, 'MiniMax-M3.1-Flash', control),
    for (final model in [
      'minimax/minimax-m3.1-flash:free',
      'minimax/minimax-m4',
    ])
      (
        kOpenRouterApiBaseUrl,
        model,
        <String, dynamic>{'reasoning_effort': 'none'},
      ),
  ]) {
    test(
      '$model rejects unsupported controls $parameters before HTTP',
      () async {
        final transport = _Transport([]);
        final events = await _run(
          transport,
          _profile(url),
          model: model,
          parameters: parameters,
        );
        check(events.whereType<DirectStreamError>()).isNotEmpty();
        check(transport.requests).isEmpty();
      },
    );
  }

  test(
    'international Responses sends full reasoning and image history',
    () async {
      final transport = _Transport([
        {
          'id': 'resp_1',
          'object': 'response',
          'status': 'completed',
          'output': [
            {
              'id': 'msg-1',
              'type': 'message',
              'role': 'assistant',
              'status': 'completed',
              'content': [
                {'type': 'output_text', 'text': 'Done'},
              ],
            },
          ],
        },
      ]);
      final events = await _run(
        transport,
        _profile(kMiniMaxApiBaseUrl, mode: DirectOpenAiApiMode.responses),
        parameters: const {
          'reasoning_effort': 'high',
          'store': true,
          'previous_response_id': 'old-response',
          'conversation': 'old-conversation',
        },
      );
      check(events.whereType<DirectStreamError>()).isEmpty();
      final request = transport.requests.single;
      check(request.uri.toString()).equals('$kMiniMaxApiBaseUrl/responses');
      final body = _body(request);
      check(body['reasoning'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'effort': 'high'});
      check(body['store']).isA<bool>().isFalse();
      check(body.containsKey('previous_response_id')).isFalse();
      check(body.containsKey('conversation')).isFalse();
      final input = body['input'] as List;
      check(input.singleWhere((item) => item['type'] == 'reasoning')['summary'])
          .isA<List<Object?>>()
          .deepEquals([
            {'type': 'summary_text', 'text': 'Keep this reasoning'},
          ]);
      check(jsonEncode(input)).contains(_image);
    },
  );

  for (final mode in DirectOpenAiApiMode.values) {
    test(
      'MiniMax $mode replays tool result and reasoning on the next HTTP round',
      () async {
        final responses = mode == DirectOpenAiApiMode.responses;
        final transport = _Transport([
          if (responses)
            {
              'id': 'resp-tool',
              'status': 'completed',
              'output': [
                {
                  'type': 'reasoning',
                  'id': 'reason-1',
                  'summary': [
                    {'type': 'summary_text', 'text': 'Need lookup'},
                  ],
                },
                {
                  'type': 'function_call',
                  'id': 'fc-1',
                  'call_id': 'call-1',
                  'name': 'lookup',
                  'arguments': '{}',
                  'status': 'completed',
                },
              ],
            }
          else
            {
              'id': 'chat-tool',
              'choices': [
                {
                  'index': 0,
                  'finish_reason': 'tool_calls',
                  'message': {
                    'role': 'assistant',
                    'reasoning_content': 'Need lookup',
                    'tool_calls': [
                      {
                        'id': 'call-1',
                        'type': 'function',
                        'function': {'name': 'lookup', 'arguments': '{}'},
                      },
                    ],
                  },
                },
              ],
            },
          if (responses)
            {
              'id': 'resp-final',
              'status': 'completed',
              'output': [
                {
                  'id': 'msg-final',
                  'type': 'message',
                  'role': 'assistant',
                  'status': 'completed',
                  'content': [
                    {'type': 'output_text', 'text': 'Done'},
                  ],
                },
              ],
            }
          else
            _completion,
        ]);
        final run = _adapter(transport).startCompletion(
          _profile(kMiniMaxApiBaseUrl, mode: mode),
          DirectCompletionRequest(
            remoteModelId: 'MiniMax-M3.1-Flash',
            messages: [
              DirectChatMessage(
                role: 'user',
                parts: const [
                  DirectTextPart('Look up this image'),
                  DirectImagePart(_image),
                ],
              ),
            ],
            tools: _tools(),
          ),
        );
        final events = await run.events.toList();
        await run.done;
        check(events.whereType<DirectStreamError>()).isEmpty();
        check(transport.requests).length.equals(2);
        final first = _body(transport.requests.first);
        final second = _body(transport.requests.last);
        check(first['tools']).isA<List<Object?>>().isNotEmpty();
        check(jsonEncode(second)).contains(_image);
        if (responses) {
          final input = second['input'] as List;
          check(
            input.singleWhere(
              (item) => item['type'] == 'reasoning' && item['id'] == 'reason-1',
            )['summary'],
          ).isA<List<Object?>>().deepEquals([
            {'type': 'summary_text', 'text': 'Need lookup'},
          ]);
          check(
            input.any(
              (dynamic item) =>
                  item['type'] == 'function_call' &&
                  item['call_id'] == 'call-1',
            ),
          ).isTrue();
          check(
            input.any(
              (dynamic item) =>
                  item['type'] == 'function_call_output' &&
                  item['call_id'] == 'call-1' &&
                  item['output'] == 'lookup result',
            ),
          ).isTrue();
          check(second.containsKey('previous_response_id')).isFalse();
        } else {
          final messages = second['messages'] as List;
          check(messages[1]['reasoning_content']).equals('Need lookup');
          check(messages[1]['tool_calls'][0]['id']).equals('call-1');
          check(messages[2]['tool_call_id']).equals('call-1');
          check(messages[2]['content']).equals('lookup result');
        }
      },
    );
  }

  test('M4 Responses withholds tools on the forced final round', () async {
    final transport = _Transport([
      for (var i = 0; i < 3; i++)
        {
          'id': 'resp-$i',
          'status': 'completed',
          'output': [
            {
              'id': 'fc-$i',
              'type': 'function_call',
              'call_id': 'call-$i',
              'name': 'lookup',
              'arguments': '{}',
              'status': 'completed',
            },
          ],
        },
      {
        'id': 'resp-final',
        'status': 'completed',
        'output': [
          {
            'id': 'msg-final',
            'type': 'message',
            'role': 'assistant',
            'status': 'completed',
            'content': [
              {'type': 'output_text', 'text': 'Done'},
            ],
          },
        ],
      },
    ]);
    final run = _adapter(transport).startCompletion(
      _profile(kMiniMaxApiBaseUrl, mode: DirectOpenAiApiMode.responses),
      DirectCompletionRequest(
        remoteModelId: 'MiniMax-M4',
        messages: [
          DirectChatMessage(
            role: 'user',
            parts: const [DirectTextPart('Look up')],
          ),
        ],
        tools: _tools(fail: true),
      ),
    );
    final events = await run.events.toList();
    await run.done;
    check(events.whereType<DirectStreamError>()).isEmpty();
    check(transport.requests).length.equals(4);
    check(_body(transport.requests.first)['tools'])
        .isA<List<Object?>>()
        .isNotEmpty();
    final last = _body(transport.requests.last);
    check(last.containsKey('tools')).isFalse();
    check(last.containsKey('tool_choice')).isFalse();
    check(last.containsKey('parallel_tool_calls')).isFalse();
    check(jsonEncode(last['input'])).contains('call-2');
  });

  test('Responses rejects none effort before HTTP', () async {
    final transport = _Transport([]);
    final events = await _run(
      transport,
      _profile(kMiniMaxApiBaseUrl, mode: DirectOpenAiApiMode.responses),
      parameters: const {
        'reasoning': {'effort': 'none'},
      },
    );
    check(events.whereType<DirectStreamError>()).isNotEmpty();
    check(transport.requests).isEmpty();
  });

  test(
    'M3 disabled thinking and explicit legacy/custom requests remain intact',
    () async {
      for (final model in ['MiniMax-M3', 'MiniMax-M2.7', 'my-custom-model']) {
        final transport = _Transport([_completion]);
        final events = await _run(
          transport,
          _profile(kMiniMaxApiBaseUrl),
          model: model,
          parameters: const {
            'thinking': {'type': 'disabled'},
            'service_tier': 'priority',
          },
        );
        check(events.whereType<DirectStreamError>()).isEmpty();
        check(_body(transport.requests.single)['model']).equals(model);
        check(_body(transport.requests.single)['thinking'])
            .isA<Map<String, dynamic>>()
            .deepEquals({'type': 'disabled'});
        check(_body(transport.requests.single)['service_tier'])
            .equals('priority');
      }
    },
  );

  test(
    'gateway picker limits only MiniMax text and retains gateway metadata',
    () async {
      final transport = _Transport([
        {
          'data': [
            {'id': 'other/provider'},
            {'id': 'minimax/minimax-m4', 'context_length': 1048576},
            {'id': 'minimax/minimax-m3', 'context_length': 524288},
            {'id': 'minimax/minimax-m2.7'},
            {
              'id': 'minimax/image-model',
              'architecture': {
                'output_modalities': ['image'],
              },
            },
            {'id': 'minimax/minimax-m3.1-flash:free', 'context_length': 262144},
          ],
        },
      ]);
      final models = await _adapter(transport)
          .listModels(_profile(kOpenRouterApiBaseUrl));
      check(models.map((model) => model.id)).deepEquals([
        'other/provider',
        'minimax/minimax-m3.1-flash:free',
        'minimax/minimax-m3',
        'minimax/minimax-m2.7',
        'minimax/image-model',
        'minimax/minimax-m4',
      ]);
      check(models[1].capabilities['context_length']).equals(262144);
      check(models[3].capabilities['ordinary_model_choice']).equals(false);
      check(models[4].capabilities.containsKey('ordinary_model_choice'))
          .isFalse();
      check(models[2].capabilities['context_length']).equals(524288);
      check(models[5].capabilities['context_length']).equals(1048576);
    },
  );

  test(
    'gateway Flash serializes its verified route and gateway reasoning',
    () async {
      final transport = _Transport([_completion]);
      final events = await _run(
        transport,
        _profile(kOpenRouterApiBaseUrl),
        model: 'minimax/minimax-m3.1-flash:free',
        parameters: const {'reasoning_effort': 'high'},
      );
      check(events.whereType<DirectStreamError>()).isEmpty();
      final body = _body(transport.requests.single);
      check(body['model']).equals('minimax/minimax-m3.1-flash:free');
      check(body['reasoning'])
          .isA<Map<String, dynamic>>()
          .deepEquals({'effort': 'high'});
      check(body.containsKey('reasoning_effort')).isFalse();
      check((body['messages'] as List).first['reasoning_content'])
          .equals('Keep this reasoning');
    },
  );

  test(
    'unrelated providers and lookalike URLs retain their controls',
    () async {
      for (final url in [
        'https://example.com/v1',
        'https://api.minimax.io.example.com/v1',
        'http://api.minimax.io/v1',
        'https://api.minimax.io/v2',
        'https://api.minimax.io',
        'https://api.minimax.io/v1/extra',
      ]) {
        final transport = _Transport([_completion]);
        final events = await _run(
          transport,
          _profile(url),
          parameters: const {
            'reasoning_effort': 'none',
            'service_tier': 'priority',
          },
        );
        check(events.whereType<DirectStreamError>()).isEmpty();
        final body = _body(transport.requests.single);
        check(body['reasoning_effort']).equals('none');
        check(body['service_tier']).equals('priority');
        check((body['messages'] as List).first.containsKey('reasoning_content'))
            .isA<bool>()
            .isFalse();
      }
    },
  );
}

const _image = 'data:image/png;base64,aGVsbG8=';
const _completion = {
  'id': 'completion-1',
  'choices': [
    {
      'index': 0,
      'message': {'role': 'assistant', 'content': 'Done'},
      'finish_reason': 'stop',
    },
  ],
};

DirectConnectionProfile _profile(
  String url, {
  DirectOpenAiApiMode mode = DirectOpenAiApiMode.chatCompletions,
}) => DirectConnectionProfile(
  id: 'offline-fixture',
  name: 'Offline fixture',
  adapterKey: kOpenAiCompatibleAdapterKey,
  baseUrl: url,
  openAiApiMode: mode,
);

OpenAiCompatibleAdapter _adapter(_Transport transport) =>
    OpenAiCompatibleAdapter(
      dioFactory: (_) => Dio()..httpClientAdapter = transport,
    );

Future<List<DirectStreamEvent>> _run(
  _Transport transport,
  DirectConnectionProfile profile, {
  String model = 'MiniMax-M3.1-Flash',
  Map<String, dynamic> parameters = const {},
}) async {
  final run = _adapter(transport).startCompletion(
    profile,
    DirectCompletionRequest(
      remoteModelId: model,
      parameters: parameters,
      messages: [
        DirectChatMessage(
          role: 'assistant',
          parts: const [DirectTextPart('Previous answer')],
          reasoning: 'Keep this reasoning',
        ),
        DirectChatMessage(
          role: 'user',
          parts: const [
            DirectTextPart('Describe this image'),
            DirectImagePart(_image),
          ],
        ),
      ],
    ),
  );
  final events = await run.events.toList();
  await run.done;
  return events;
}

DirectToolRuntime _tools({bool fail = false}) => DirectToolRuntime(
  definitions: [
    DirectToolDefinition(
      name: 'lookup',
      serverId: 'fixture',
      serverName: 'Fixture',
      remoteName: 'lookup',
      displayName: 'Lookup',
      description: 'Offline lookup',
      approvalFingerprint: 'a' * 64,
      inputSchema: const {'type': 'object'},
    ),
  ],
  requestApproval: (callId, definition, arguments) => DirectToolApprovalHandle(
    request: DirectToolApprovalRequest(
      id: 'approval',
      serverName: definition.serverName,
      toolName: definition.displayName,
      callId: callId,
      argumentsJson: jsonEncode(arguments),
    ),
    decision: Future.value(DirectToolApprovalDecision.allowOnce),
    requiresUserDecision: false,
  ),
  execute: (_, _) async =>
      DirectToolResult(text: 'lookup result', isError: fail),
);

Map<String, dynamic> _body(RequestOptions request) =>
    request.extra['serializedBody'] as Map<String, dynamic>;

final class _Transport implements HttpClientAdapter {
  _Transport(this.replies);
  final List<Map<String, dynamic>> replies;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests.add(options);
    if (requestStream != null) {
      options.extra['serializedBody'] = jsonDecode(
        await utf8.decoder.bind(requestStream).join(),
      );
    }
    return ResponseBody.fromString(
      jsonEncode({
        if (options.path == 'responses') 'object': 'response',
        if (options.path == 'responses') 'created_at': 1,
        ...replies.removeAt(0),
      }),
      200,
      headers: {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}
