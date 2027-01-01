import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show kMaxAnswerServerWords;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:conduit_core/features/librechat/services/librechat_http_client.dart'
    show libreChatErrorOf;
import 'package:conduit_core/models/answer_failure.dart' show AnswerErrorCode;
import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show nextSameOriginRedirectRequest;
import 'package:conduit_core/services/api_service.dart'
    show KnowledgeUploadRefused;
import 'package:conduit_core/services/server_said.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

void main() {
  DioException refused(Object? body, {int status = 400}) {
    final request = RequestOptions(path: '/api/v1/tides');
    return DioException(
      requestOptions: request,
      response: Response(
        requestOptions: request,
        statusCode: status,
        data: body,
      ),
    );
  }

  /// As a request to the server called Harbour keeps it.
  DioException answered(Object? body, {int status = 400}) {
    final error = refused(body, status: status);
    keepServerSaid(error, (raw) => serverSaidIn(raw, name: 'Harbour'));
    return error;
  }

  test('what a server said is its own reason, never a page, JSON or the app\'s '
      'text', () {
    for (final (body, words) in <(Object?, String?)>[
      ({'detail': 'Schedule too frequent.'}, 'Schedule too frequent.'),
      ({'message': 'No tides today.'}, 'No tides today.'),
      ('Upstream is asleep', 'Upstream is asleep'),
      // Where the request asked for the bytes.
      (utf8.encode('{"detail": "No copies here."}'), 'No copies here.'),
      (utf8.encode('<html><body>502 Bad Gateway</body></html>'), null),
      (utf8.encode('{"detail": "cut'), null),
      ('<html><body>502 Bad Gateway</body></html>', null),
      ({'detail': '{"loc":["body"],"msg":"x"}'}, null),
      (
        {
          'detail': [
            {
              'loc': <String>['body', 'name'],
              'type': 'missing',
            },
          ],
        },
        null,
      ),
      ({'detail': '\u202E '}, null),
      (<int>[60, 104], null),
      (null, null),
    ]) {
      check(
        because: '$body',
        serverSaid(answered(body, status: 422))?.words,
      ).equals(words);
    }
    final request = RequestOptions(path: '/');
    check(
      serverSaid(
        DioException.connectionTimeout(
          timeout: Duration.zero,
          requestOptions: request,
        ),
      ),
    ).isNull();
    check(serverSaid(StateError('a text for developers'))).isNull();
    // Refused by the app itself, before anything was asked.
    check(
      serverSaid(refused({'detail': 'Authentication required'}, status: 401)),
    ).isNull();
  });

  test('what the account sends is taken out where the error is read', () {
    final error = refused({'detail': 'Unknown gate tide-gate-4711 here'});
    keepServerSaid(
      error,
      (raw) =>
          serverSaidIn(raw, name: 'Harbour', secrets: const ['tide-gate-4711']),
    );
    final said = serverSaid(error)!;
    check(said.name).equals('Harbour');
    check(said.words)
      ..startsWith('Unknown gate ')
      ..not((it) => it.contains('4711'));
    // A label's value may stand on the next line.
    check(
        serverSaidIn(
          'It read\npass\u200Bword:\norchid-private-note\nand stopped',
          name: 'Harbour',
        )!.words,
      )
      ..startsWith('It read\n')
      ..not((it) => it.contains('orchid'));
    // Nothing fit to show stays nothing.
    final page = refused('<html></html>');
    keepServerSaid(page, (raw) => serverSaidIn(raw, name: 'Harbour'));
    check(serverSaid(page)).isNull();
  });

  test('what somebody typed that can hold a secret is found in the request, '
      'and nothing else', () {
    Set<String> typed(Object? body, {String path = '/api/v1/tides'}) =>
        typedSecrets(RequestOptions(path: path, data: body));
    const hook = 'https://Hooks.example/in/harbour-4711-tide?to=lighthouse-9';
    check(
      typed({
        'url': hook,
        'events': <String>['tide.high'],
      }),
    ).deepEquals({
      hook,
      'https://hooks.example/in/harbour-4711-tide?to=lighthouse-9',
      '/in/harbour-4711-tide',
      '/in/harbour-4711-tide?to=lighthouse-9',
      'harbour-4711-tide',
      'lighthouse-9',
    });
    // A short one counts, too, but for a word of every such address.
    check(typed('https://hooks.example/webhooks/ebb-42/api')).deepEquals({
      'https://hooks.example/webhooks/ebb-42/api',
      '/webhooks/ebb-42/api',
      'ebb-42',
    });
    // It was typed into the request that a redirect made a read of.
    final posted = RequestOptions(
      method: 'POST',
      baseUrl: 'https://harbour.example',
      path: '/api/v1/tools/id/tides/valves/user/update',
      data: {'gate': 'orchid-note'},
    );
    final read = nextSameOriginRedirectRequest(
      options: posted,
      response: Response(
        requestOptions: posted,
        statusCode: 303,
        headers: Headers.fromMap({
          'location': ['/api/v1/tides'],
        }),
      ),
    )!;
    check(read.data).isNull();
    check(typedSecrets(read)).deepEquals({'orchid-note'});
    check(typed(['https://hooks.example/a%zz-harbour/b%E0%A4-harbour/low%20water%209']))
      ..contains('a%zz-harbour')
      ..contains('low water 9');
    check(
      typed({
        'name': 'High tide reminder',
        'content': 'See https://tides.example for more.',
        'api_key': 'orchid-note',
        'auth': {'password': 'low-water'},
      }),
    ).deepEquals({'orchid-note', 'low-water'});
    check(
      typed({
        'gate': 'orchid-note',
        'unit': 'm',
      }, path: '/api/v1/tools/id/tides/valves/user/update'),
    ).deepEquals({'orchid-note'});
  });

  test('a reason about several files keeps a line for each', () {
    final said = serverSaidIn(
      'tides.pdf: too large\n\nharbour.txt: empty',
      name: 'Harbour',
    );
    check(said?.words).equals('tides.pdf: too large\nharbour.txt: empty');
    check(serverSaid(KnowledgeUploadRefused('x', said: said))).equals(said);

    // All of them together are as long as one may be, and end with a whole one.
    final many = serverSaidIn(
      [for (var i = 100; i < 200; i++) 'tides-$i.pdf: too large'].join('\n'),
      name: 'Harbour',
    )!.words;
    check(many.runes.length)
      ..isLessOrEqual(kMaxAnswerServerWords)
      ..isGreaterThan(kMaxAnswerServerWords - 25);
    check(many).endsWith('.pdf: too large');
    check(serverSaidIn('${'ß' * 900}\nmore', name: 'Harbour')!.words.runes)
        .length
        .equals(kMaxAnswerServerWords);
  });

  test('LibreChat\'s own words count, the app\'s about LibreChat do not', () {
    check(
      serverSaid(
        const LibreChatApiException(message: 'Too many memories.', said: true),
      ),
    ).equals((name: 'LibreChat', words: 'Too many memories.'));
    check(serverSaid(const LibreChatApiException(message: 'No answer came.')))
        .isNull();
  });

  test('why LibreChat did not do it is the app\'s to say, unless LibreChat '
      'said so', () {
    LibreChatApiException answeredBy(int status, [Object? body]) =>
        libreChatErrorOf(refused(body, status: status));
    LibreChatApiException unanswered(DioExceptionType type) => libreChatErrorOf(
      DioException(
        requestOptions: RequestOptions(path: '/'),
        type: type,
      ),
    );
    LibreChatApiException movedToHttps(int status) {
      final request = RequestOptions(
        path: 'http://harbour.example/api/memories',
      );
      return libreChatErrorOf(
        DioException(
          requestOptions: request,
          response: Response(
            requestOptions: request,
            statusCode: status,
            headers: Headers.fromMap({
              'location': ['https://harbour.example/api/memories'],
            }),
          ),
        ),
      );
    }

    const refusedOne = AnswerErrorCode.refused;
    const signedOut = AnswerErrorCode.signedOut;
    // What a message says of it, then a change: a memory's, or the switch.
    for (final (error, message, change)
        in <(Object, AnswerErrorCode?, AnswerErrorCode?)>[
          (const LibreChatSessionExpiredException(), signedOut, signedOut),
          (
            answeredBy(403, {'message': LibreChatApiException.bannedMessage}),
            AnswerErrorCode.accountBlocked,
            AnswerErrorCode.accountBlocked,
          ),
          (const LibreChatIllegalRequestException(), refusedOne, null),
          (
            unanswered(DioExceptionType.connectionError),
            AnswerErrorCode.unreachable,
            AnswerErrorCode.unreachable,
          ),
          (
            unanswered(DioExceptionType.receiveTimeout),
            AnswerErrorCode.timedOut,
            AnswerErrorCode.timedOut,
          ),
          (
            const LibreChatApiException(message: 'x', needsHttps: true),
            AnswerErrorCode.libreChatHttpsOnly,
            AnswerErrorCode.libreChatHttpsOnly,
          ),
          for (final status in [301, 308])
            (
              movedToHttps(status),
              AnswerErrorCode.libreChatHttpsOnly,
              AnswerErrorCode.libreChatHttpsOnly,
            ),
          for (final body in [null, '', '<html>Not here</html>']) ...[
            (answeredBy(400, body), refusedOne, null),
            (answeredBy(401, body), signedOut, signedOut),
            (answeredBy(402, body), AnswerErrorCode.noCredit, null),
            (answeredBy(403, body), refusedOne, null),
            (answeredBy(404, body), refusedOne, null),
            (
              answeredBy(429, body),
              AnswerErrorCode.tooManyRequests,
              AnswerErrorCode.tooManyRequests,
            ),
            (
              answeredBy(502, body),
              AnswerErrorCode.serverProblem,
              AnswerErrorCode.serverProblem,
            ),
          ],
          // It gave its own reason.
          (answeredBy(400, {'message': 'Too many memories.'}), null, null),
          (answeredBy(401, {'message': 'Not today.'}), null, null),
          (const LibreChatApiException(message: 'No answer came.'), null, null),
          (answered({'detail': 'No tides today.'}), null, null),
        ]) {
      check(
        because: '$error, a message',
        refusalCode(error, aMessage: true),
      ).equals(message);
      check(
        because: '$error, a change',
        refusalCode(error, aMessage: false),
      ).equals(change);
    }
  });
}
