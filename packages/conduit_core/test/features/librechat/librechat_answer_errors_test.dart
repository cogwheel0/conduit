import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/librechat/models/librechat_cookies.dart';
import 'package:conduit_core/features/librechat/models/librechat_message.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/models/librechat_session.dart';
import 'package:conduit_core/features/librechat/models/librechat_stream_event.dart';
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_api_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart';
import 'package:conduit_core/features/librechat/services/librechat_message_mapper.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_handle.dart';
import 'package:conduit_core/models/rights_unread.dart';
import 'package:conduit_core/features/librechat/services/librechat_session_store.dart';
import 'package:conduit_core/features/librechat/services/librechat_stream_client.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/services/sse_frame_scanner.dart';
import 'package:conduit_core/testing.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

const _harbour = AnswerSource('LibreChat', name: 'Harbour');

LibreChatStreamEvent _last(String fixture) {
  final text = File('test/features/librechat/fixtures/streams/$fixture')
      .readAsStringSync();
  return [
    for (final frame in SseFrameScanner().addChunk(text))
      ?LibreChatStreamEvent.fromFrame(event: frame.event, data: frame.data),
  ].last;
}

void main() {
  test('a refusal in a final frame is one, not JSON', () {
    final frame = _last('refused_final.sse') as LibreChatStreamFinal;
    final error = LibreChatMessageMapper.errorOf(
      LibreChatMessage.fromJson(frame.responseMessage)!,
      _harbour,
    )!;
    check(error.failure!.known).equals(AnswerErrorCode.tooManyRequests);
    check(error.failure!.name).equals('Harbour');
    check(error.failure!.words).isNull();
    check(error.content!).not((it) => it.contains('{'));
  });

  test('a model the server does not have says to pick another', () {
    final failed = _last('unknown_model.sse') as LibreChatStreamFailed;
    final error = libreChatReplyError(failed.message, _harbour);
    check(error.failure!.known).equals(AnswerErrorCode.modelUnavailable);
    check(error.failure!.words).isNull();
  });

  test('a typed error frame says what its saved reply says', () {
    const typed = '{"type":"api_error","message":"The tide is out."}';
    final live =
        LibreChatStreamEvent.fromFrame(event: 'error', data: typed)!
            as LibreChatStreamFailed;
    check(libreChatReplyError(live.message, _harbour))
        .equals(libreChatReplyError(typed, _harbour));
    // One without a type keeps its words alone.
    final plain =
        LibreChatStreamEvent.fromFrame(
              event: 'error',
              data: '{"error":"The tide is out."}',
            )!
            as LibreChatStreamFailed;
    check(plain.message).equals('The tide is out.');
  });

  for (final (text, code, words) in [
    (
      '{"type":"token_balance","balance":0,"tokenCost":12}',
      AnswerErrorCode.noCredit,
      null,
    ),
    (
      '{"type":"INPUT_LENGTH","info":"9000 / 8000"}',
      AnswerErrorCode.chatTooLong,
      null,
    ),
    ('{"type":"refusal"}', AnswerErrorCode.declined, null),
    ('{"type":"model_stream_closed"}', AnswerErrorCode.cutOff, null),
    ('{"type":"no_user_key"}', AnswerErrorCode.refused, null),
    (
      'Could not finish. {"type":"upstream_model_error","status":503,'
          '"message":"Down for repairs."}',
      AnswerErrorCode.serverProblem,
      'Could not finish. Down for repairs.',
    ),
    ('The tide is out.', AnswerErrorCode.refused, 'The tide is out.'),
    for (final type in ['server_error', 'api_error'])
      (
        '{"type":"$type","message":"The tide is out."}',
        AnswerErrorCode.serverProblem,
        'The tide is out.',
      ),
    ('{"text":"The tide is out."}', AnswerErrorCode.refused, 'The tide is out.'),
    (null, AnswerErrorCode.serverProblem, null),
  ]) {
    test('reads $text', () {
      final failure = libreChatReplyError(text, _harbour).failure!;
      check(failure.known).equals(code);
      check(failure.words).equals(words);
    });
  }

  test('a reply and its saved copy keep nothing the app sent', () {
    const header = 'tide-table-9f3k2';
    const token = 'tide-access-7c1x4q8z';
    const cookie = 'tide-refresh-5m2w9r6t';
    const escaped = r'tide"table\8d2m6';
    final client = LibreChatHttpClient(
      server: const LibreChatServer(
        baseUrl: 'http://localhost:0',
        customHeaders: {'X-Gate': 'Bearer $header', 'X-Pier': escaped},
      ),
      session: LibreChatSessionHandle(
        session: LibreChatSession(
          accessToken: token,
          user: const LibreChatUser(id: 'u1'),
          cookies: LibreChatCookies.of(const [
            LibreChatCookie(name: 'refreshToken', value: cookie),
            LibreChatCookie(name: 'token_provider', value: 'librechat'),
          ]),
        ),
        store: InMemoryLibreChatSessionStore(),
        renew: (session) async => session,
      ),
    );
    addTearDown(client.close);
    final source = libreChatSource(LibreChatApiService(client));
    check(source.secrets).not((it) => it.contains('librechat'));
    for (final text in [
      for (final key in [header, token, cookie]) ...[
        'No entry for $key.',
        // Across the cut too.
        '${'x' * 490} No entry for $key.',
      ],
      // Spelled as JSON spells it.
      jsonEncode({'message': 'No entry for $escaped.'}),
    ]) {
      final payload = LibreChatMessageMapper.messagePayload(
        LibreChatMessage.fromJson({
          'messageId': 'a1',
          'conversationId': 'c1',
          'isCreatedByUser': false,
          'error': true,
          'text': text,
        })!,
        source: source,
      );
      final live = libreChatReplyError(text, source);
      check(live.failure!.words!).not((it) => it.contains('tide'));
      check(live.content!).not((it) => it.contains('tide'));
      check((payload['error'] as Map)['content']).equals(live.content);
      check(jsonEncode(payload)).not((it) => it.contains('tide'));
    }
  });

  test(
    'a saved refusal keeps its place in the chat, whatever a cookie holds',
    () {
      final handle = LibreChatSessionHandle(
        session: LibreChatSession(
          accessToken: 'tide-access-1',
          user: const LibreChatUser(id: 'u1'),
          cookies: LibreChatCookies.of(const [
            LibreChatCookie(name: 'mode', value: 'a'),
            LibreChatCookie(name: 'refreshToken', value: 'a1b2c3'),
          ]),
        ),
        store: InMemoryLibreChatSessionStore(),
        renew: (session) async => session,
      );
      const said = 'No entry for a1b2c3 at a pier.';
      const filtered = 'No entry for [REDACTED] at a pier.';
      final payload = LibreChatMessageMapper.messagePayload(
        LibreChatMessage.fromJson({
          'messageId': 'a1b2c3-reply',
          'parentMessageId': 'a1b2c3-question',
          'conversationId': 'a1b2c3-chat',
          'isCreatedByUser': false,
          'model': 'a1b2c3-model',
          'error': true,
          'text': said,
          'content': [
            {'type': 'think', 'think': said},
            {
              'type': 'text',
              'text': {'value': said, 'annotations': <Object?>[]},
            },
            {'type': 'error', 'error': said},
          ],
        })!,
        childrenIds: const ['a1b2c3-next'],
        source: AnswerSource('LibreChat', secrets: handle.sentValues),
      );
      check(payload)
        ..['id'].equals('a1b2c3-reply')
        ..['parentId'].equals('a1b2c3-question')
        ..['role'].equals('assistant')
        ..['model'].equals('a1b2c3-model')
        ..['content'].equals(filtered);
      check(payload['childrenIds'] as List).deepEquals(['a1b2c3-next']);
      check(jsonEncode(payload)).not((it) => it.contains('for a1b2c3'));
      check(payload[kLibreChatPayloadKey] as Map).deepEquals({
        'messageId': 'a1b2c3-reply',
        'parentMessageId': 'a1b2c3-question',
        'conversationId': 'a1b2c3-chat',
        'isCreatedByUser': false,
        'model': 'a1b2c3-model',
        'error': true,
        'text': filtered,
        'content': [
          {'type': 'think', 'think': filtered},
          {
            'type': 'text',
            'text': {'value': filtered, 'annotations': <Object?>[]},
          },
          {'type': 'error', 'error': filtered},
        ],
      });
    },
  );

  test(
    'a refusal says nothing its request carried, whoever reads it',
    () async {
      const header = 'tide-table-9f3k2';
      const cookie = 'tide-refresh-5m2w9r6t';
      const said = 'No entry for $header or $cookie.';
      final denied = 'event: error\ndata: ${jsonEncode({'text': said})}\n\n';
      final fake = FakeLibreChatServer()
        ..on(
          'POST',
          '/api/agents/chat/refused',
          (_, _) =>
              FakeLibreChatResponse.json({'message': said}, statusCode: 403),
        )
        ..on(
          'POST',
          '/api/agents/chat/later',
          (_, _) =>
              FakeLibreChatResponse.json({'message': said}, statusCode: 503),
        )
        ..on(
          'POST',
          '/api/agents/chat/(denied|resume)',
          (_, _) => FakeLibreChatResponse(
            200,
            body: denied,
            contentType: 'text/event-stream',
          ),
        );
      final client = LibreChatHttpClient(
        server: const LibreChatServer(
          baseUrl: 'http://localhost:0',
          customHeaders: {'X-Gate': header},
        ),
        session: LibreChatSessionHandle(
          session: LibreChatSession(
            accessToken: 'tide-access-1',
            user: const LibreChatUser(id: 'u1'),
            cookies: LibreChatCookies.of(const [
              LibreChatCookie(name: 'refreshToken', value: cookie),
            ]),
          ),
          store: InMemoryLibreChatSessionStore(),
          renew: (session) async => session,
        ),
        adapter: fake,
      );
      addTearDown(client.close);
      // More renewals than a session remembers, while the answer comes.
      fake.on('POST', '/api/agents/chat/slow', (_, _) async {
        for (var round = 0; round < 40; round++) {
          await client.session!.absorbCookies([
            'refreshToken=tide-new-$round; Path=/',
          ]);
        }
        check(client.sentSecrets).not((it) => it.contains(cookie));
        return FakeLibreChatResponse.json({'message': said}, statusCode: 403);
      });
      final streams = LibreChatStreamClient(client);
      LibreChatTurnRequest to(String endpoint) => LibreChatTurnRequest(
        text: 'Hi',
        endpoint: endpoint,
        clientRequestId: 'turn-1',
      );
      for (final (name, ask) in <(String, Future<Object?> Function())>[
        ('refused', () => streams.start(to('refused'))),
        ('later', () => streams.start(to('later'))),
        ('denied', () => streams.start(to('denied'))),
        ('resumed', () => streams.resumeAfterAction(const {})),
        ('slow', () => streams.start(to('slow'))),
      ]) {
        final error = await ask().then<Object?>(
          (_) => null,
          onError: (Object error) => error,
        );
        final refusal = error! as LibreChatApiException;
        check(because: name, refusal.message).equals(said);
        check(
          because: name,
          libreChatRefusalText(refusal),
        ).equals('No entry for [REDACTED] or [REDACTED].');
        // As the chat keeps it once another account is in charge.
        final kept = libreChatAnswerError(refusal, _harbour);
        check(because: name, kept.content!).not((it) => it.contains('tide'));
        check(
          because: name,
          kept.failure!.words ?? '',
        ).not((it) => it.contains('tide'));
      }
    },
  );

  test('a renewal that a proxy refused keeps nothing it quotes', () {
    const key = 'tide-table-9f3k2';
    const refused = LibreChatApiException(
      message: 'No entry for $key.',
      sent: [key],
    );
    check(libreChatAnswerError(refused, _harbour).content)
        .equals('No entry for [REDACTED].');
  });

  test('no number of cookies pushes out what is sent now', () async {
    LibreChatCookie cookie(int n, String round) =>
        LibreChatCookie(name: 'c$n', value: 'tide-$round-$n');
    final handle = LibreChatSessionHandle(
      session: LibreChatSession(
        accessToken: 'tide-access-1',
        user: const LibreChatUser(id: 'u1'),
        cookies: LibreChatCookies.of([
          for (var n = 0; n < 40; n++) cookie(n, 'old'),
        ]),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (session) async => session,
    );
    check(handle.sentValues)
      ..length.equals(41)
      ..contains('tide-access-1')
      ..contains('tide-old-0');
    // One renewed over and over: only its former values are let go.
    for (var round = 0; round < 60; round++) {
      await handle.absorbCookies(['c0=tide-new-$round; Path=/']);
    }
    check(handle.sentValues)
      ..length.equals(41 + 24)
      ..contains('tide-access-1')
      ..contains('tide-old-1')
      ..contains('tide-new-59')
      ..contains('tide-new-58')
      ..not((it) => it.contains('tide-new-0'));
  });

  test('the secrets of a source are the ones of the moment', () async {
    final handle = LibreChatSessionHandle(
      session: LibreChatSession(
        accessToken: 'tide-access-1',
        user: const LibreChatUser(id: 'u1'),
        cookies: LibreChatCookies.of(const [
          LibreChatCookie(name: 'refreshToken', value: 'q7-refresh'),
          LibreChatCookie(name: 'token_provider', value: 'librechat'),
        ]),
      ),
      store: InMemoryLibreChatSessionStore(),
      renew: (session) async => session,
    );
    final client = LibreChatHttpClient(
      server: const LibreChatServer(baseUrl: 'http://localhost:0'),
      session: handle,
    );
    addTearDown(client.close);
    final source = libreChatSource(LibreChatApiService(client));
    // Renewed while the reply runs: the answer can quote either.
    await handle.absorbCookies(['refreshToken=w3-refresh; Path=/']);
    check(source.secrets)
      ..contains('tide-access-1')
      ..contains('q7-refresh')
      ..contains('w3-refresh')
      ..not((it) => it.contains('librechat'));
  });

  test('a server that gave no answer is told from one that refused', () {
    final request = RequestOptions();
    bool notReached(DioException error) =>
        libreChatNotReached(libreChatErrorOf(error));
    DioException answered(int status) => DioException.badResponse(
      statusCode: status,
      requestOptions: request,
      response: Response<Object?>(requestOptions: request, statusCode: status),
    );
    for (final type in [
      DioExceptionType.connectionError,
      DioExceptionType.connectionTimeout,
      DioExceptionType.receiveTimeout,
    ]) {
      check(notReached(DioException(requestOptions: request, type: type)))
          .isTrue();
    }
    // A proxy that can't reach the server behind it.
    check([502, 503, 504].map(answered).every(notReached)).isTrue();
    check([400, 403, 404, 500].map(answered).any(notReached)).isFalse();
    check(
      notReached(
        DioException(
          requestOptions: request,
          error: const TailscaleRouteRefused(TailscaleRefusalReason.off),
        ),
      ),
    ).isFalse();
    check(libreChatNotReached(const LibreChatSessionExpiredException()))
        .isFalse();
    // What the account may do, which could not be read for the same reasons.
    bool unread(DioException? error) => libreChatNotReached(
      RightsUnread(error == null ? null : libreChatErrorOf(error)),
    );
    check(unread(null)).isTrue();
    check(unread(answered(503))).isTrue();
    check(unread(answered(500))).isFalse();
  });

  test('a request that failed is told by what answered it', () {
    AnswerErrorCode of(LibreChatApiException error) =>
        libreChatAnswerError(error, _harbour).failure!.known!;
    LibreChatApiException refused(int status, Object? body) =>
        LibreChatApiException.fromResponse(
          Response<Object?>(
            requestOptions: RequestOptions(),
            statusCode: status,
            data: body,
          ),
        );
    check(of(const LibreChatSessionExpiredException()))
        .equals(AnswerErrorCode.signedOut);
    check(of(refused(403, LibreChatApiException.bannedMessage)))
        .equals(AnswerErrorCode.accountBlocked);
    check(of(refused(429, null))).equals(AnswerErrorCode.tooManyRequests);
    check(of(refused(502, '<html></html>')))
        .equals(AnswerErrorCode.serverProblem);
    check(of(const LibreChatIllegalRequestException()))
        .equals(AnswerErrorCode.refused);
    // Its status alone would say that it was refused.
    check(
      of(
        const LibreChatApiException(
          message: 'Moved',
          statusCode: 308,
          needsHttps: true,
        ),
      ),
    ).equals(AnswerErrorCode.libreChatHttpsOnly);
    // What Conduit says itself is kept: it tells what to do.
    const own = LibreChatApiException(message: 'Attach the file again.');
    check(libreChatAnswerError(own, _harbour).content).equals(own.message);
    // Conduit's own words for a bare refusal are never said to be theirs.
    check(libreChatAnswerError(refused(400, null), _harbour).failure!.words)
        .isNull();
  });
}
