import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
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

  test('what a server said is its own reason, never a page, JSON or the app\'s '
      'text', () {
    for (final (body, words) in <(Object?, String?)>[
      ({'detail': 'Schedule too frequent.'}, 'Schedule too frequent.'),
      ({'message': 'No tides today.'}, 'No tides today.'),
      ('Upstream is asleep', 'Upstream is asleep'),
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
        serverSaid(refused(body, status: 422))?.words,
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
    // Nothing fit to show stays nothing.
    final page = refused('<html></html>');
    keepServerSaid(page, (raw) => serverSaidIn(raw, name: 'Harbour'));
    check(serverSaid(page)).isNull();
  });

  test('a reason about several files keeps a line for each', () {
    final said = serverSaidIn(
      'tides.pdf: too large\n\nharbour.txt: empty',
      name: 'Harbour',
    );
    check(said?.words).equals('tides.pdf: too large\nharbour.txt: empty');
    check(serverSaid(KnowledgeUploadRefused('x', said: said))).equals(said);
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
}
