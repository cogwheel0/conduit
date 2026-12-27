import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:clock/clock.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/providers/answer_requested_at.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionTarget;
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A server that takes a minute for each answer, on the test's clock, and
/// refuses the first [refusals] completion requests as one before 0.9 does.
final class _Server implements HttpClientAdapter {
  _Server({this.refusals = 0});

  int refusals;
  DateTime now = DateTime.utc(2026, 12, 20, 9);
  final requestedAt = <DateTime>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final completion = options.path == '/api/chat/completions';
    if (completion) requestedAt.add(now);
    now = now.add(const Duration(minutes: 1));
    final refused = completion && refusals-- > 0;
    return ResponseBody.fromString(
      jsonEncode(
        refused
            ? {'detail': 'user_message is unsupported'}
            : completion
            ? {'task_id': 'task-1', 'status': true}
            : {'version': '0.14.3'},
      ),
      refused ? 400 : 200,
      headers: {
        Headers.contentTypeHeader: ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  Future<ProviderContainer> asked(
    _Server server, {
    List<ChatCompletionTarget>? messageIds,
  }) async {
    final container = ProviderContainer(
      overrides: [
        reviewerModeProvider.overrideWithValue(false),
        isAuthenticatedProvider2.overrideWithValue(true),
        authTokenProvider3.overrideWithValue('token'),
        currentUserProvider2.overrideWithValue(null),
        activeServerProvider.overrideWith(
          (ref) async => const ServerConfig(
            id: 'tide',
            name: 'Tide',
            url: 'https://tide.invalid',
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(activeServerProvider.future);
    container.read(apiAuthTokenMirrorProvider.notifier).set('token', account: 'tide');
    final api = container.read(apiServiceProvider)!;
    api.dio.httpClientAdapter = server;
    await withClock(
      Clock(() => server.now),
      () => api.sendMessageSession(
        messages: const [
          {'role': 'user', 'content': 'Herons?'},
        ],
        model: 'gpt-5',
        responseMessageId: 'answer',
        userMessage: const {'id': 'question', 'content': 'Herons?'},
        messageIds: messageIds,
        // Reads the server's version first.
        queueIfRunning: true,
      ),
    );
    return container;
  }

  test("an answer's time is when its request goes out, after what is read for "
      'it', () async {
    final server = _Server();
    final container = await asked(server);
    check(server.requestedAt).deepEquals([DateTime.utc(2026, 12, 20, 9, 1)]);
    check(container.read(answerRequestedAtProvider))
        .deepEquals({'answer': server.requestedAt.single});
  });

  test('a request made a second time in the older form counts anew', () async {
    final server = _Server(refusals: 1);
    final container = await asked(server);
    check(server.requestedAt).length.equals(2);
    check(container.read(answerRequestedAtProvider))
        .deepEquals({'answer': server.requestedAt.last});
  });

  test('the answers of a comparison go out together', () async {
    final container = await asked(
      _Server(),
      messageIds: const [
        ChatCompletionTarget(
          modelId: 'gpt-5',
          messageId: 'answer',
          modelIdx: 0,
        ),
        ChatCompletionTarget(modelId: 'gpt-6', messageId: 'other', modelIdx: 1),
      ],
    );
    check(container.read(answerRequestedAtProvider).keys)
        .unorderedEquals(['answer', 'other']);
  });

  test('only the newest are kept', () {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final times = container.read(answerRequestedAtProvider.notifier);
    for (var i = 0; i < AnswerRequestedAt.limit; i++) {
      times.note(['answer-$i']);
    }
    // Asked again, the oldest is the newest.
    times
      ..note(['answer-0'])
      ..note(['one-more']);
    check(container.read(answerRequestedAtProvider))
      ..length.equals(AnswerRequestedAt.limit)
      ..containsKey('answer-0')
      ..containsKey('one-more')
      ..not((it) => it.containsKey('answer-1'));
  });
}
