import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/services/direct_adapter_helpers.dart';
import 'package:conduit_core/features/tether/tether_relay_failure.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/openwebui_answer_error.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

DioException _refusal(int status, Object? body) {
  final options = RequestOptions(path: '/chat');
  return DioException(
    requestOptions: options,
    type: DioExceptionType.badResponse,
    response: Response<Object?>(
      requestOptions: options,
      statusCode: status,
      data: body,
    ),
  );
}

void main() {
  group('a provider refusal', () {
    Map<String, Object?> error({Object? code, String? type, String? message}) =>
        {
          'error': {'code': ?code, 'type': ?type, 'message': ?message},
        };
    final cases = <(String, int, Object?, AnswerErrorCode)>[
      ('401', 401, null, AnswerErrorCode.keyRejected),
      (
        '403 with words is never the key',
        403,
        error(message: 'Not on this plan.'),
        AnswerErrorCode.refused,
      ),
      ('402', 402, null, AnswerErrorCode.noCredit),
      (
        '429 alone',
        429,
        error(message: 'Slow down.'),
        AnswerErrorCode.tooManyRequests,
      ),
      (
        '429 for the quota',
        429,
        error(code: 'insufficient_quota'),
        AnswerErrorCode.noCredit,
      ),
      (
        '404 without a code',
        404,
        error(message: 'Nothing here.'),
        AnswerErrorCode.refused,
      ),
      (
        '404 for the model',
        404,
        error(code: 'model_not_found'),
        AnswerErrorCode.modelUnavailable,
      ),
      (
        '400 too long',
        400,
        error(code: 'context_length_exceeded', type: 'invalid_request_error'),
        AnswerErrorCode.chatTooLong,
      ),
      (
        '400 whose reason a gateway passes on in the text',
        400,
        error(
          type: 'invalid_request_error',
          message: jsonEncode({
            'error': {'code': 'context_length_exceeded'},
          }),
        ),
        AnswerErrorCode.chatTooLong,
      ),
      (
        '400 for the content',
        400,
        error(code: 'content_policy_violation'),
        AnswerErrorCode.declined,
      ),
      (
        '400 for tools',
        400,
        error(message: 'demo does not support tools'),
        AnswerErrorCode.toolsUnsupported,
      ),
      (
        '400 for images',
        400,
        error(message: 'At most 4 images per request.'),
        AnswerErrorCode.tooManyImages,
      ),
      (
        '500 whose words hold other numbers',
        500,
        error(message: 'Shard 404 of 400 is down.'),
        AnswerErrorCode.serverProblem,
      ),
      ('504', 504, null, AnswerErrorCode.timedOut),
    ];
    for (final (name, status, body, code) in cases) {
      test(name, () async {
        final failure = await normalizeDirectProviderErrorWithBody(
          _refusal(status, body),
        );
        check(failure.failure!.code).equals(code);
      });
    }

    test('in a stream names its own status and code', () {
      AnswerErrorCode of(Object? payload) =>
          directReportedError(payload).failure!.code;
      // OpenRouter answers 200 and puts the status in the body.
      check(of({'code': 402, 'message': 'Add credits.'}))
          .equals(AnswerErrorCode.noCredit);
      check(of({'code': 'server_error', 'message': 'Oops.'}))
          .equals(AnswerErrorCode.serverProblem);
      check(of({'message': 'No.'})).equals(AnswerErrorCode.refused);
      check(of(<String, Object?>{})).equals(AnswerErrorCode.serverProblem);
    });

    test('by its code whatever its words mention', () {
      for (final words in [
        'At most 4 images per request.',
        'demo does not support tools',
      ]) {
        check(
          answerErrorCodeOf(
            providerCode: 'server_error',
            words: words,
            limitsImages: true,
          ),
        ).equals(AnswerErrorCode.serverProblem);
        check(
          answerErrorCodeOf(status: 503, words: words, limitsImages: true),
        ).equals(AnswerErrorCode.serverProblem);
      }
    });

    test('by its own code, not one its text quotes', () {
      final quoted = jsonEncode({'code': 'server_error'});
      check(
        providerErrorCodeIn({
          'error': {'code': 'insufficient_quota', 'message': quoted},
        }).code,
      ).equals('insufficient_quota');
      check(
        providerErrorCodeIn({
          'error': {'type': 'rate_limit_error', 'message': quoted},
        }).code,
      ).equals('rate_limit_error');
      // Without one of its own, the quoted one is all there is.
      check(
        providerErrorCodeIn({
          'error': {'code': 429, 'message': quoted},
        }),
      ).equals((status: 429, code: 'server_error'));
    });

    test('names no setting that has no say in what was sent', () {
      check(
        answerErrorCodeOf(status: 400, words: 'At most 4 images per request.'),
      ).equals(AnswerErrorCode.refused);
    });

    test('without an answer is a connection or a timeout', () {
      AnswerErrorCode of(DioExceptionType type) => normalizeDirectProviderError(
        DioException(requestOptions: RequestOptions(), type: type),
      ).failure!.code;
      check(of(DioExceptionType.connectionError))
          .equals(AnswerErrorCode.unreachable);
      check(of(DioExceptionType.receiveTimeout))
          .equals(AnswerErrorCode.timedOut);
    });
  });

  test('a secret at the cut never leaves a fragment in the words', () {
    const key = 'tide-secret-crossing-the-boundary';
    for (final lead in [480, 505, 511]) {
      final failure = safeDirectFailure(
        directReportedError({'message': '${'x' * lead} $key'}).failure,
        const [key],
      )!;
      check(failure.words!).not((it) => it.contains('tide'));
    }
  });

  group('the words of a server', () {
    test('keep what a person can read', () {
      const said = 'Free tier users do not have access to this model.';
      check(answerServerWords(said)).equals(said);
      check(answerServerWords('  two\n\nlines\t here '))
          .equals('two lines here');
      for (final said in [
        'Use a value < 3 and > 1 {x}',
        '[429] Slow down.',
        '[Errno 61] Connect call failed',
      ]) {
        check(answerServerWords(said)).equals(said);
      }
    });

    test('lose tokens and keys, wherever they stand', () {
      const own = 'tide-secret-4711';
      for (final raw in [
        'Incorrect API key provided: sk-abcDEF1234567890.',
        'Bad token $own for this account',
        'Authorization: Bearer abc.def-ghi',
        'See https://api.example.test/v1?key=abc123SECRET&model=demo',
        'See https://user:abc123SECRET@api.example.test/v1',
        'eyJhbGciOiJIUzI1.eyJzdWIiOiIxMjM0.abc123SECRET expired',
      ]) {
        final words = answerServerWords(raw, sensitiveValues: const [own])!;
        check(words).contains('[REDACTED]');
        for (final secret in [own, 'abc123SECRET', 'sk-abc', 'def-ghi']) {
          check(words).not((it) => it.contains(secret));
        }
      }
    });

    test('a secret split by an invisible character is still found', () {
      check(
        answerServerWords(
          'token tide\u200B-secret-4711',
          sensitiveValues: const ['tide-secret-4711'],
        ),
      ).equals('token [REDACTED]');
    });

    test('are nothing for a page or a body', () {
      for (final raw in [
        '<!DOCTYPE html><html><body>Bad Gateway</body></html>',
        'Error: <b>no</b>',
        '{"type":"model_rate_limit"}',
        '[{"loc":["body"],"msg":"field required"}]',
        '[123,null]',
        '[null]',
        '[]',
        'Failed with {"detail": "no"}',
        ' \u202E ',
        '',
      ]) {
        check(because: raw, answerServerWords(raw)).isNull();
      }
    });

    test('are the same when they are filtered again', () {
      const own = 'tide-secret-4711';
      final shared = jsonDecode(
        File('test/fixtures/transcript/error_wording.json').readAsStringSync(),
      ) as Map;
      for (final said in [
        for (final item in shared['cases'] as List)
          ?((item as Map)['error'] as Map)['content'] as String?,
        'Authorization: Bearer $own\nThe key is wrong. Ask for a new one.',
        'Cookie: gate=$own\r\nNo entry.',
        'api_key: $own, then nothing',
        'Bearer $own is wrong',
        'Cookie: [REDACTED]; csrftoken=$own',
        'x' * 600,
      ]) {
        final once = answerServerWords(said, sensitiveValues: const [own]);
        check(
          because: said,
          answerServerWords(once, sensitiveValues: const [own]),
        ).equals(once);
      }
      check(
        answerServerWords(
          answerServerWords('Authorization: Bearer $own\nThe key is wrong.'),
        ),
      ).equals('Authorization: [REDACTED]\nThe key is wrong.');
      // A marker of the server's own does not end the masking.
      check(
        answerServerWords('Cookie: [REDACTED]; csrftoken=$own'),
      ).equals('Cookie: [REDACTED]');
    });

    test('are shown of a copy read without its account', () {
      final shared = jsonDecode(
        File('test/fixtures/transcript/error_wording.json').readAsStringSync(),
      ) as Map;
      for (final saved
          in (shared['savedFailures'] as List).cast<Map<String, dynamic>>()) {
        final shown = answerErrorText(
          ChatMessageError(
            content: saved['content'] as String,
            failure: AnswerFailure(AnswerErrorCode.parse(saved['code'])!),
          ),
        );
        final words = saved['words'] as String?;
        words == null
            ? check(because: '${saved['name']}', shown)
                  .not((it) => it.contains('detail'))
            : check(because: '${saved['name']}', shown).equals(words);
      }
    });

    test('cannot reorder the line they stand in', () {
      check(answerServerWords('safe \u202Egnp.exe\u2066 \u200Fend'))
          .equals('safe gnp.exe end');
    });

    test('stop at 512 characters', () {
      final words = answerServerWords('🌊' * 5000)!;
      check(words.runes.length).equals(kMaxAnswerServerWords);
      check(words).endsWith('…');
    });
  });

  group('what is stored', () {
    const home = AnswerSource('Ollama', name: 'Home Ollama');

    test('names the connection, and tells a synced chat only its kind', () {
      final error = answerErrorFor(
        AnswerErrorCode.refused,
        home,
        words: 'Not today.',
      );
      check(error.content).equals(
        "Ollama didn't take this message. Try again, or pick another model. "
        'Ollama says: "Not today."',
      );
      check(error.failure!.name).equals('Home Ollama');
      check(error.failure!.words).equals('Not today.');
      final generic = answerErrorFor(
        AnswerErrorCode.unreachable,
        const AnswerSource(AnswerSource.genericKind, name: 'Attic'),
      );
      check(generic.content!).startsWith("The provider couldn't be reached.");
    });

    test('keeps words only where a second line shows them', () {
      final error = answerErrorFor(
        AnswerErrorCode.timedOut,
        home,
        words: 'upstream 10.0.0.1',
      );
      check(error.failure!.words).isNull();
      check(error.content!).not((it) => it.contains('10.0.0.1'));
      final spoken = answerErrorWithoutWords(
        answerErrorFor(AnswerErrorCode.refused, home, words: 'Not today.'),
        CoreStrings.of('en'),
      )!;
      check(spoken).contains('Home Ollama');
      check(spoken).not((it) => it.contains('Not today'));
      final german = CoreStrings.of('de');
      check(
        answerErrorWithoutWords(
          answerErrorFor(
            AnswerErrorCode.refused,
            const AnswerSource(AnswerSource.genericKind),
          ),
          german,
        ),
      ).equals(german.answerErrorRefused(german.answerErrorProvider));
    });

    test('survives storage, an unknown code included', () {
      ChatMessage message(Object? error) => ChatMessage.fromJson({
        'id': 'a1',
        'role': 'assistant',
        'content': '',
        'timestamp': '2026-12-22T10:00:00.000Z',
        'error': error,
      });
      final error = answerErrorFor(
        AnswerErrorCode.noCredit,
        home,
        words: 'No.',
      );
      final stored = jsonDecode(
        jsonEncode(message(null).copyWith(error: error)),
      );
      check(ChatMessage.fromJson(stored as Map<String, dynamic>).error)
          .equals(error);
      final newer = message({
        'content': 'The tide is out.',
        kAnswerFailureKey: {'code': 'tideOut', 'name': 'Bay'},
      }).error!;
      check(newer.failure!.known).isNull();
      check(newer.toJson()[kAnswerFailureKey]).isNotNull();
      check(message({'content': 'old'}).error!.failure).isNull();
    });

    test('stays off the server, and comes back with its copy', () {
      final error = answerErrorFor(AnswerErrorCode.refused, home, words: 'No.');
      final answer = <String, dynamic>{
        'id': 'a1',
        'role': 'assistant',
        'content': '',
        'error': error.toJson(),
        'versions': [
          {'id': 'v1', 'error': error.toJson()},
        ],
      };
      final chat = <String, dynamic>{
        'title': 'Tides',
        'messages': [answer],
        'history': {
          'currentId': 'a1',
          'messages': {'a1': answer},
        },
      };
      final before = jsonEncode(chat);
      final pushed = withoutAnswerFailures(chat)! as Map<String, dynamic>;
      check(jsonEncode(chat)).equals(before);
      check(jsonEncode(pushed))
        ..not((it) => it.contains(kAnswerFailureKey))
        ..not((it) => it.contains('Home Ollama'))
        ..contains(jsonEncode(error.content));
      check((pushed['history'] as Map)['currentId']).equals('a1');

      final served =
          ((pushed['history'] as Map)['messages'] as Map)['a1']
              as Map<String, dynamic>;
      final kept = withStoredTetherRecord(served, jsonEncode(answer));
      check((kept['error'] as Map)[kAnswerFailureKey]).isNotNull();
      // Another error has replaced it: the old reason is not its reason.
      final other = withStoredTetherRecord({
        ...served,
        'error': {'content': 'Something else.'},
      }, jsonEncode(answer));
      check((other['error'] as Map)[kAnswerFailureKey]).isNull();
    });
  });

  group('an error Open WebUI relays', () {
    ChatMessageError read(String? content, {Object? raw}) =>
        openWebUiAnswerError(
          content,
          viaTether: false,
          serverName: 'Study',
          raw: raw,
        );

    test('keeps its text and gets a code', () {
      final error = read(
        'You are out of quota.',
        raw: {'message': 'You are out of quota.', 'code': 'insufficient_quota'},
      );
      check(error.content).equals('You are out of quota.');
      check(error.failure!.known).equals(AnswerErrorCode.noCredit);
      check(error.failure!.name).equals('Study');
      // The saved copy has the text alone.
      check(keptAnswerError(read('You are out of quota.'), error))
          .equals(error);
      // A copy that has the code says more than a text read before it.
      check(keptAnswerError(error, read('You are out of quota.')))
          .equals(error);
      check(keptAnswerError(read('Other.'), error).content).equals('Other.');
    });

    test('that came with a code alone keeps it, and says its sentence', () {
      final error = read(null, raw: {'code': 'model_not_found'});
      check(error.failure!.known).equals(AnswerErrorCode.modelUnavailable);
      check(keptAnswerError(read(null), error)).equals(error);
      check(answerErrorText(error)).startsWith("This model isn't available");
      final served = withStoredTetherRecord({
        'error': <String, dynamic>{},
      }, jsonEncode({'error': error.toJson()}));
      check((served['error'] as Map)[kAnswerFailureKey]).isNotNull();
    });

    test('is read from the saved copy when that has the code', () {
      check(savedAnswerFailure({'content': 'No.'})).isNull();
      final failure = savedAnswerFailure({
        'content': 'No such model.',
        'code': 'model_not_found',
      })!;
      check(failure.known).equals(AnswerErrorCode.modelUnavailable);
      // One whose code gives no reason leaves the text to say it.
      const vague = {'content': 'No.', 'code': 'invalid_request_error'};
      check(savedAnswerFailure(vague)).isNull();
      check(
        savedAnswerFailure({'content': 'No.', 'code': 'server_error'})!.known,
      ).equals(AnswerErrorCode.serverProblem);
    });

    test('that was saved shows no part of what this app sent', () {
      const secret = 'tide-secret-crossing-the-boundary';
      final said = '${'x' * 500} $secret';
      final saved = savedAnswerFailure({
        'content': said,
        'code': 'model_not_found',
      })!;
      check(saved.words).isNull();
      final own = ownAnswerFailure(
        saved,
        content: said,
        serverName: 'Study',
        sensitiveValues: const [secret],
      );
      check(own.words!)
        ..startsWith('xxx')
        ..not((it) => it.contains('tide'));
    });

    test('keeps the more exact reason of two for the same text', () {
      ChatMessageError error(AnswerErrorCode? code, [String text = 'No.']) =>
          ChatMessageError(
            content: text,
            failure: code == null ? null : AnswerFailure(code, name: 'Study'),
          );
      const model = AnswerErrorCode.modelUnavailable;
      const refused = AnswerErrorCode.refused;
      const problem = AnswerErrorCode.serverProblem;
      const busy = AnswerErrorCode.tooManyRequests;
      for (final (here, served, kept) in [
        (refused, model, model),
        (problem, model, model),
        // By a 429, and by the code saved with the same words.
        (busy, AnswerErrorCode.noCredit, AnswerErrorCode.noCredit),
        (refused, busy, busy),
        (busy, refused, busy),
        (AnswerErrorCode.unknown, refused, refused),
        (model, refused, model),
        (model, null, model),
        (refused, null, refused),
        (null, model, model),
        (AnswerErrorCode.noCredit, model, AnswerErrorCode.noCredit),
      ]) {
        final because = '$here here, $served in the copy';
        check(
          because: because,
          keptAnswerError(error(served), error(here)).failure?.known,
        ).equals(kept);
        final answer = ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: '',
          timestamp: DateTime(2026),
          error: error(served),
        );
        check(
          because: because,
          withTetherRecordOf(answer, localError: error(here))
              .error!
              .failure
              ?.known,
        ).equals(kept);
      }
      // Of another request's error, nothing.
      check(keptAnswerError(error(model, 'Gone.'), error(problem)))
          .equals(error(model, 'Gone.'));
    });

    test('takes a more exact code beside the name and words it has', () {
      final here = read('No such model.');
      check(here.failure!.known).equals(AnswerErrorCode.refused);
      const served = {'content': 'No such model.', 'code': 'model_not_found'};
      void exact(ChatMessageError error) => check(error.failure!)
        ..has((it) => it.known, 'known')
            .equals(AnswerErrorCode.modelUnavailable)
        ..has((it) => it.name, 'name').equals('Study')
        ..has((it) => it.words, 'words').equals('No such model.');
      exact(keptAnswerError(savedAnswerError(served)!, here));
      // The same where the stored copy is replaced by the server's.
      final stored = withStoredTetherRecord({
        'error': served,
      }, jsonEncode({'error': here.toJson()}));
      exact(savedAnswerError(stored['error'])!);
    });

    test('keeps the more exact stored reason over a copy that has one', () {
      Map<String, dynamic> error(AnswerErrorCode code, {String? name}) =>
          ChatMessageError(
            content: 'No.',
            failure: AnswerFailure(code, name: name, words: 'No.'),
          ).toJson();
      AnswerFailure stored(
        Map<String, dynamic> served,
        Map<String, dynamic> here,
      ) => savedAnswerError(
        withStoredTetherRecord({
          'error': served,
        }, jsonEncode({'error': here}))['error'],
      )!.failure!;
      final credit = error(AnswerErrorCode.noCredit, name: 'Study');
      for (final served in [
        AnswerErrorCode.serverProblem,
        AnswerErrorCode.tooManyRequests,
      ]) {
        check(stored(error(served), credit))
          ..has((it) => it.known, 'known').equals(AnswerErrorCode.noCredit)
          ..has((it) => it.name, 'name').equals('Study');
      }
      // The better of two alike is the one that has a name.
      check(
        stored(credit, error(AnswerErrorCode.noCredit)).name,
      ).equals('Study');
    });

    test('of a newer version is no crash beside a copy that has none', () {
      ChatMessageError newer(String? name) => ChatMessageError(
        content: 'No.',
        failure: AnswerFailure.fromJson({'code': 'tideOut', 'name': ?name}),
      );
      check(keptAnswerError(newer('Bay'), newer(null)).failure!.name)
          .equals('Bay');
      check(keptAnswerError(newer(null), newer('Bay')).failure!.name)
          .equals('Bay');
    });

    test('is the same without words, whether they are empty or missing', () {
      final known = ChatMessageError(
        content: '',
        failure: AnswerFailure(AnswerErrorCode.timedOut),
      );
      check(keptAnswerError(read(null), known)).equals(known);
    });

    test('without a code shows its words, and nothing without words', () {
      check(read('Model is asleep.').failure!.known)
          .equals(AnswerErrorCode.refused);
      check(read(null).failure!.known).equals(AnswerErrorCode.unknown);
    });

    test('a failed relay to a device is still that', () {
      final error = read('503: Tether is offline.');
      check(error.relay).equals(TetherRelayFailure.unavailable);
      check(error.failure).isNull();
      // Also one read as a relay only once its device is known, or stored
      // with both.
      final late = withTetherRecord(
        ChatMessage(
          id: 'a1',
          role: 'assistant',
          content: '',
          timestamp: DateTime(2026),
          error: ChatMessageError(
            content: 'Open WebUI: Server Connection Error',
            failure: AnswerFailure(AnswerErrorCode.serverProblem),
          ),
        ),
      ).error!;
      check(late.relay).equals(TetherRelayFailure.interrupted);
      check(late.failure).isNull();
      final stored = ChatMessage.fromJson({
        'id': 'a1',
        'role': 'assistant',
        'content': '',
        'timestamp': '2026-12-22T10:00:00.000Z',
        'error': {
          'content': 'No.',
          kTetherRelayErrorKey: 'interrupted',
          kAnswerFailureKey: {'code': 'serverProblem'},
        },
      }).error!;
      check(stored.relay).equals(TetherRelayFailure.interrupted);
      check(stored.failure).isNull();
    });
  });

  group('the text shown', () {
    test('names the tool server, and a synced chat only its kind', () {
      final failure = DirectProviderException.toolServer(
        'x',
        'Rig tools',
      ).failure!;
      final error = answerErrorFor(
        failure.code,
        AnswerSource('MCP', name: failure.toolServer),
      );
      check(answerErrorText(error))
          .startsWith("The tool server Rig tools couldn't be used.");
      check(error.content!).not((it) => it.contains('Rig tools'));
    });

    test('holds no key of a raw text, whoever said it', () {
      const own = 'tide-secret-4711';
      const raw = 'No model for sk-abcDEF1234567890 and $own.';
      final read = openWebUiAnswerError(
        raw,
        viaTether: false,
        serverName: 'Study',
        sensitiveValues: const [own],
      );
      check(read.content).equals(raw);
      check(answerErrorText(read))
        ..contains('Study')
        ..contains('No model for [REDACTED] and [REDACTED].');
      for (final error in [
        const ChatMessageError(content: raw),
        ChatMessageError(
          content: raw,
          failure: AnswerFailure(AnswerErrorCode.modelUnavailable),
        ),
      ]) {
        check(answerErrorText(error))
          ..startsWith('No model for [REDACTED]')
          ..not((it) => it.contains('sk-abc'));
      }
    });

    test('is the sentence where the words are not for showing', () {
      final error = openWebUiAnswerError(
        'upstream tide-secret-4711 timed out',
        viaTether: false,
        serverName: 'Study',
        status: 504,
      );
      check(answerErrorText(error)).not((it) => it.contains('tide'));
    });
  });
}
