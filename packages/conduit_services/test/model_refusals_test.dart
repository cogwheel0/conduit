import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerSource;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/services/api_service.dart'
    show TemporaryChatNeedsConnectionException;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionHttpException;
import 'package:conduit_core/services/openwebui_answer_error.dart'
    show openWebUiAnswerError;
import 'package:conduit_services/src/model_refusals.dart';
import 'package:test/test.dart';

void main() {
  test('a request that failed carries why as a code, and no code for what only '
      'a developer could read', () {
    const source = AnswerSource('Open WebUI', name: 'Harbour');
    final failure = openWebUiAnswerError(
      'No tides today.',
      status: 400,
      viaTether: false,
      serverName: 'Harbour',
    ).failure;
    check(
      answerFailureArgs(
        ChatCompletionHttpException(400, 'No tides today.', failure: failure),
        source: source,
      ),
    ).deepEquals({
      'reason': 'answerFailure',
      'failure': 'refused',
      'name': 'Harbour',
      'words': 'No tides today.',
    });
    check(
      answerFailureArgs(
        const TemporaryChatNeedsConnectionException(httpsOnly: true),
        source: source,
      )['failure'],
    ).equals('httpsOnly');
    check(answerFailureArgs(StateError('synthetic'), source: source)).isEmpty();
  });

  // The Mac app and the native iPhone page run the same file: a reason added
  // to the core fails here until it is in it, and there until they know it.
  test('the shared cases hold every reason, with the args it is sent with', () {
    final file = jsonDecode(
      File('../conduit_core/test/fixtures/transcript/backend_refusals.json')
          .readAsStringSync(),
    ) as Map<String, dynamic>;
    check({
      for (final entry in (file['cases'] as List).cast<Map<String, dynamic>>())
        entry['name']: entry['args'],
    }).deepEquals({
      for (final reason in ChatBackendNotReady.values)
        reason.name: backendRefusal(reason, model: 'retired').args,
    });
  });
}
