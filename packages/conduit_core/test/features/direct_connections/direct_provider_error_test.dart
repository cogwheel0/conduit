import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart';
import 'package:conduit_core/features/direct_connections/services/direct_http_client.dart';
import 'package:conduit_core/features/direct_connections/services/ollama_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/openai_compatible_adapter.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

DioException _httpError(int status, ResponseBody body) {
  final options = RequestOptions(path: '/chat/completions');
  return DioException.badResponse(
    statusCode: status,
    requestOptions: options,
    response: Response<ResponseBody>(
      requestOptions: options,
      statusCode: status,
      data: body,
    ),
  );
}

void main() {
  test('a failed streamed response keeps the provider explanation', () async {
    final error = _httpError(
      403,
      ResponseBody.fromString(
        '{"error":{"message":"Free tier users do not have access to this '
        'model.","type":"no_providers_available"}}',
        403,
      ),
    );

    final normalized = await normalizeDirectProviderErrorWithBody(error);

    check(normalized.statusCode).equals(403);
    check(normalized.message).equals(
      'The provider returned HTTP 403: Free tier users do not have access '
      'to this model.',
    );
  });

  test('a reflected key is redacted before the detail is clipped', () async {
    final key = 'sk-${'a1b2c3d4' * 8}';
    final error = _httpError(
      401,
      ResponseBody.fromString(
        '{"error":{"message":"${'x' * 449} invalid key $key"}}',
        401,
      ),
    );

    final normalized = await normalizeDirectProviderErrorWithBody(
      error,
      sensitiveValues: [key],
    );

    check(normalized.statusCode).equals(401);
    // Redaction must keep the provider's explanation, not fall back to the
    // bare status code.
    check(normalized.message).contains('invalid key');
    check(normalized.message).not((it) => it.contains(key.substring(0, 16)));
    check(normalized.message).not((it) => it.contains('a1b2c3d4a1b2'));
  });

  test('an unreadable error body falls back to the status code', () async {
    final error = _httpError(502, ResponseBody.fromString('<html>', 502));

    final normalized = await normalizeDirectProviderErrorWithBody(error);

    check(normalized.statusCode).equals(502);
    check(normalized.message).equals('The provider returned HTTP 502.');
  });

  test('Pydantic HTTP 422 detail lists surface field errors and redact secrets', () async {
    final flat = _httpError(
      422,
      ResponseBody.fromString(
        '{"detail":[{"type":"literal_error","loc":["body","reasoning_effort"],'
        '"msg":"Input should be \'low\', \'medium\' or \'high\'"}]}',
        422,
      ),
    );
    final flatNormalized = await normalizeDirectProviderErrorWithBody(flat);
    check(flatNormalized.statusCode).equals(422);
    check(flatNormalized.message).equals(
      "The provider returned HTTP 422: reasoning_effort: Input should be "
      "'low', 'medium' or 'high'",
    );

    final key = 'sk-${'b2c3d4e5' * 8}';
    final wrapped = _httpError(
      422,
      ResponseBody.fromString(
        '{"object":"error","message":{"detail":['
        '{"type":"extra_forbidden","loc":["body","messages",1,"assistant","reasoning_content"],'
        '"msg":"Extra inputs are not permitted for $key"},'
        '{"loc":["body"],"msg":"Invalid payload"}'
        ']}}',
        422,
      ),
    );
    final wrappedNormalized = await normalizeDirectProviderErrorWithBody(
      wrapped,
      sensitiveValues: [key],
    );
    check(wrappedNormalized.statusCode).equals(422);
    check(wrappedNormalized.message)
      ..contains('reasoning_content: Extra inputs are not permitted')
      ..contains('Invalid payload')
      ..not((it) => it.contains(key.substring(0, 16)));

    final empty = _httpError(
      422,
      ResponseBody.fromString('{"detail":[]}', 422),
    );
    final emptyNormalized = await normalizeDirectProviderErrorWithBody(empty);
    check(emptyNormalized.statusCode).equals(422);
    check(emptyNormalized.message).equals('The provider returned HTTP 422.');
  });

  for (final adapterKey in [kOpenAiCompatibleAdapterKey, kOllamaAdapterKey]) {
    for (final status in [403, 200]) {
      test('$adapterKey ends a run with no part of a key it echoes, and with '
          'its status ($status)', () async {
        const key = 'tide-table-9f3k2-lantern-row';
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final served = server.listen((request) async {
          await request.drain<void>();
          final error = jsonEncode({
            // Rejected outright, or reported in a stream; the key stands
            // across the cut.
            'error': {'message': '${'x' * 500} $key'},
          });
          final streams = status == 200 && !request.uri.path.contains('/api/');
          request.response
            ..statusCode = status
            ..headers.contentType = streams
                ? ContentType('text', 'event-stream')
                : ContentType.json
            ..write(streams ? 'data: $error\n\n' : '$error\n');
          await request.response.close();
        });
        final pool = DirectHttpClientPool();
        final adapter = adapterKey == kOllamaAdapterKey
            ? OllamaAdapter(clientPool: pool)
            : OpenAiCompatibleAdapter(clientPool: pool);
        addTearDown(() async {
          pool.dispose();
          await served.cancel();
          await server.close(force: true);
        });
        final run = adapter.startCompletion(
          DirectConnectionProfile(
            id: 'p1',
            name: 'Paper boats',
            adapterKey: adapterKey,
            baseUrl:
                'http://127.0.0.1:${server.port}'
                '${adapterKey == kOllamaAdapterKey ? '' : '/v1'}',
            customHeaders: const {'X-Gate': key},
          ),
          DirectCompletionRequest(
            remoteModelId: 'model',
            messages: [DirectChatMessage.text(role: 'user', text: 'hello')],
          ),
        );
        final error = (await run.events.toList())
            .whereType<DirectStreamError>()
            .single;
        check(error.message).contains('xxx');
        check(error.message).not((it) => it.contains('tide'));
        check(error.failure!.words!).not((it) => it.contains('tide'));
        check(error.statusCode).equals(status == 200 ? null : status);
      });
    }
  }
}
