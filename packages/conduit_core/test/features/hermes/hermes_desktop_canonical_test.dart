import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_bot_chat.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages, restoreHermesDesktopRunningMessage;
import 'package:conduit_core/features/hermes/services/hermes_decision_projection.dart';
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart' show kHermesRowIdMeta;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_todo_providers.dart';
import 'package:conduit_core/features/notifications/models/notification_scope.dart';
import 'package:conduit_core/features/notifications/services/hermes_push_watches.dart';
import 'package:conduit_core/features/notifications/services/waiting_alerts.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show pushHermesSessionWatchProvider;
import 'package:conduit_core/features/hermes/providers/hermes_working_directory_providers.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        AnswerAskedHere,
        ChatMessagesNotifier,
        chatMessagesProvider,
        durableSend,
        hermesStopsRefusedProvider,
        hermesTrustedMixedSessionProvider,
        pendingHermesApprovalOf,
        stopGenerationSettledProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:dio/dio.dart';
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/misc.dart' show Override;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

part 'hermes_desktop_authority.dart';
part 'hermes_next_turn_cases.dart';
part 'hermes_own_turn_cases.dart';
part 'hermes_sent_turn_cases.dart';
part 'hermes_started_turn_cases.dart';

/// The open chat continues Hermes session `local-1`.
final class _OpenHermesChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'local:hermes_local-1',
    title: 'Tides',
    createdAt: DateTime.utc(2030),
    updatedAt: DateTime.utc(2030),
    metadata: const {'hermesSessionId': 'local-1'},
  );
}

/// [_NativeHermesChat] as a bot's Bot Chat, which keeps the bot's name.
final class _BotHermesChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_local-1',
      title: 'Bot Chat',
      createdAt: DateTime.utc(2030),
      updatedAt: DateTime.utc(2030),
      metadata: {
        'hermesSessionId': 'local-1',
        ...hermesBotChatMetadata(
          bot: const HermesBot(name: 'default', title: 'Synthetic bot'),
        ),
      },
    ),
  );
}

/// [_OpenHermesChat] as this app marks the Hermes chats it opens.
final class _NativeHermesChat extends ActiveConversationNotifier {
  @override
  Conversation? build() => markNativeHermesConversation(
    Conversation(
      id: 'local:hermes_local-1',
      title: 'Tides',
      createdAt: DateTime.utc(2030),
      updatedAt: DateTime.utc(2030),
      metadata: const {'hermesSessionId': 'local-1'},
    ),
  );
}

/// Serves `/api/status` (auth off) and the routes given, recording each
/// request with its Authorization header.
final class _Rest implements HttpClientAdapter {
  _Rest([this.routes = const {}]);

  final Map<String, (int, Object?) Function(RequestOptions)> routes;
  final requests = <String>[];

  @override
  void close({bool force = false}) {}

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final key = '${options.method} ${options.uri.path}';
    requests.add(key);
    final route = routes[key];
    final (status, body) =
        route?.call(options) ??
        (options.uri.path == '/api/status'
            ? (200, {'auth_required': false, 'gateway_running': true})
            : (404, {'detail': 'Not Found'}));
    return ResponseBody.fromString(
      jsonEncode(body),
      status,
      headers: {
        Headers.contentTypeHeader: [Headers.jsonContentType],
      },
    );
  }
}

/// Session `local-1`'s [rows] paged newest first, as a gateway that honors
/// `order=latest` pages them; each read's query goes to [queries], and
/// [afterFirst] runs once the first read is answered.
_Rest _newestFirst(
  List<Map<String, Object?>> rows,
  List<Map<String, String>> queries, {
  void Function()? afterFirst,
}) => _Rest({
  'GET /api/sessions/local-1/messages': (request) {
    queries.add(Map<String, String>.from(request.uri.queryParameters));
    final limit = int.parse(request.uri.queryParameters['limit']!);
    final offset = int.parse(request.uri.queryParameters['offset']!);
    final end = (rows.length - offset).clamp(0, rows.length);
    final start = (end - limit).clamp(0, end);
    final slice = rows.sublist(start, end);
    if (queries.length == 1) afterFirst?.call();
    return (
      200,
      {
        'session_id': 'local-1',
        'messages': slice,
        'pagination': {
          'limit': limit,
          'offset': offset,
          'order': 'latest',
          'returned': slice.length,
        },
      },
    );
  },
});

HermesDesktopApiService _service(
  _Authority gateway, {
  _Rest? rest,
  HermesDesktopAuthKind authKind = HermesDesktopAuthKind.legacyToken,
  List<Duration> retryDelays = const [Duration.zero],
  String legacyToken = 'session-token',
  HermesModelSwitchPrompt? confirmModelSwitch,
}) {
  final service = HermesDesktopApiService(
    config: HermesConfig(
      enabled: true,
      connectionId: 'harbour',
      baseUrl: 'https://hermes.example',
      mode: HermesBackendMode.desktopGateway,
      desktopAuthKind: authKind,
      desktopCredentials: HermesDesktopCredentials(
        legacyToken: legacyToken,
      ),
    ),
    dio: Dio()..httpClientAdapter = rest ?? _Rest(),
    rpc: HermesDesktopRpcClient(
      channelFactory: (_, _, {httpClient}) => gateway.channel,
    ),
    gatewayStartRetryDelays: retryDelays,
    receiptRetryDelays: const [Duration.zero, Duration.zero],
    confirmModelSwitch: confirmModelSwitch,
  );
  addTearDown(() async {
    service.close();
    await gateway.dispose();
  });
  return service;
}

Future<void> _settle() async {
  for (var i = 0; i < 5; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  test(
    'creates a GUI session with only the keys the authority takes',
    () async {
      final gateway = _Authority();
      final service = _service(gateway);

      final stored = await service.createDesktopSession(
        title: 'First message',
        options: const HermesDesktopSessionOptions(
          model: 'synthetic-model',
          provider: 'synthetic-provider',
          reasoningEffort: 'low',
          fast: true,
        ),
      );

      check(stored).equals('local-1');
      final create = gateway.calls('session.create').single;
      check(create.keys.toSet()).deepEquals({
        'request_id',
        'source',
        'model',
        'provider',
        'reasoning',
        'service_tier',
        'profile',
      });
      check(create['source']).equals('gui');
      check(create['reasoning']).equals('low');
      check(create['service_tier']).equals('priority');
      check(service.rpc.sessionAuthority).isTrue();
      check(service.desktopContract).equals(2);
      check(service.turnStateFor('local-1'))
          .equals(HermesDesktopTurnState.idle);
    },
  );

  test(
    'a create whose answer was lost is retried as the same request',
    () async {
      final gateway = _Authority();
      var attempts = 0;
      gateway.handler = (method, params) {
        if (method == 'session.create' && attempts++ == 0) {
          // The answer never arrives; the socket drops.
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('gone')),
          );
          return _Authority.silent;
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      await check(service.createDesktopSession()).throws<Object>();
      await service.createDesktopSession();

      final creates = gateway.calls('session.create');
      check(creates).length.equals(2);
      check(creates.last['request_id']).equals(creates.first['request_id']);
    },
  );

  group('the next turn:', _nextTurnCases);

  group('a turn', () {
    late _Authority gateway;
    late HermesDesktopApiService service;

    setUp(() async {
      gateway = _Authority();
      service = _service(gateway);
      await service.createDesktopSession();
    });

    late HermesResponseStream started;
    Future<List<HermesRunEvent>> stream(
      void Function() frames, {
      HermesChatInput? input,
      CancelToken? cancelToken,
    }) async {
      started = await service.streamDesktopResponse(
        input ?? HermesChatInput.text('hello'),
        sessionId: 'local-1',
        options: const HermesDesktopSessionOptions(),
        cancelToken: cancelToken,
      );
      final events = started.events.toList();
      await _settle();
      frames();
      return events.timeout(const Duration(seconds: 5));
    }

    test('is submitted with a submission id and ends when idle', () async {
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1', generation: 3);
        // Another prompt's turn on the same session is not this reply.
        gateway.event(
          'message.delta',
          {'text': 'Other turn.'},
          admission: 'adm-other',
          seq: 4,
        );
        gateway.event(
          'message.delta',
          {'text': 'Hello there.'},
          admission: 'adm-1',
          seq: 5,
          generation: 3,
        );
        // A replayed frame of the same stream position is shown once.
        gateway.event(
          'message.delta',
          {'text': 'Hello there.'},
          admission: 'adm-1',
          seq: 5,
          generation: 3,
        );
        gateway.event('session.info', {
          'running': false,
        }, admission: 'adm-other');
        gateway.event('message.complete', {
          'text': 'Hello there.',
        }, admission: 'adm-1');
        gateway.event('session.info', {
          'running': false,
          'revision': 4,
          'execution_generation': 3,
        }, admission: 'adm-1');
      });

      final submit = gateway.calls('prompt.submit').single;
      check(submit['submission_id'] as String?).isNotNull().isNotEmpty();
      // The authority said it asks a turn's questions as one form.
      check(submit['clarify_batch']).equals(true);
      check(events.whereType<HermesTokenDelta>().map((e) => e.content).join())
          .equals('Hello there.');
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.last).isA<HermesRunDone>();
    });

    _ownTurnCases(() => gateway, () => service);
    _startedTurnCases(() => gateway, () => service);

    test('a lost submit is sent again under its submission id', () async {
      var submits = 0;
      gateway.handler = (method, params) {
        if (method == 'prompt.submit' && submits++ == 0) {
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('dropped')),
          );
          return _Authority.silent;
        }
        return gateway.defaults(method, params);
      };
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        gateway.event('message.complete', {
          'text': 'Recovered.',
        }, admission: 'adm-1');
        gateway.event('session.info', {'running': false}, admission: 'adm-1');
      });

      final sent = gateway.calls('prompt.submit');
      check(sent).length.equals(2);
      check(sent.last['submission_id']).equals(sent.first['submission_id']);
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.whereType<HermesFinalOutput>().single.text)
          .equals('Recovered.');
    });

    for (final acknowledged in [false, true]) {
      test('lost ${acknowledged ? 'after' : 'before'} Hermes took it, is not '
          'said to be safe to send again', () async {
        var dropped = false;
        Object? drop() {
          dropped = true;
          scheduleMicrotask(() => gateway.incoming.addError(StateError('cut')));
          return _Authority.silent;
        }

        gateway.handler = (method, params) {
          if (method == 'prompt.submit' && !acknowledged) return drop();
          // Nothing can be asked after it either.
          if (method == 'session.resume' && dropped) {
            throw const _Refusal(4001, 'Not now.');
          }
          return gateway.defaults(method, params);
        };
        final events = await stream(() {
          if (acknowledged) drop();
        });
        final error = events.whereType<HermesRunError>().single;
        check(
          hermesRunErrorFor(error, const AnswerSource('Hermes')).failure!.known,
        ).equals(AnswerErrorCode.hermesUnsure);
        check(started.promptUnsure!()).equals(!acknowledged);
      });
    }

    test('stopping it retires its admission', () async {
      final cancel = CancelToken();
      await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        cancel.cancel();
      }, cancelToken: cancel);

      check(gateway.calls('prompt.cancel').single).deepEquals({
        'profile': 'default',
        'session_id': 'local-1',
        'admission_id': 'adm-1',
      });
      check(gateway.calls('session.interrupt')).isEmpty();
    });

    test('a lost submit that ran meanwhile leaves a later turn running',
        () async {
      var submits = 0;
      var dropped = false;
      gateway.handler = (method, params) {
        if (method == 'prompt.submit' && submits++ == 0) {
          dropped = true;
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('dropped')),
          );
          return _Authority.silent;
        }
        if (method == 'prompt.submit') {
          // It ran while the socket was down; another prompt runs now.
          return {
            'admission_id': 'adm-1',
            'ref': {'session_id': 'local-1'},
            'status': 'terminal',
          };
        }
        if (method == 'session.resume' && dropped) {
          return {...gateway.snapshot('local-1'), 'running': true};
        }
        return gateway.defaults(method, params);
      };

      await stream(() {});
      await _settle();

      check(
        service.turnStateFor('local-1'),
      ).equals(HermesDesktopTurnState.running);
    });

    test('a Stop before the submit is answered cancels only it', () async {
      final cancel = CancelToken();
      gateway.handler = (method, params) {
        // Stop lands while `prompt.submit` is on its way: no admission yet,
        // and another device's turn may be the one running.
        if (method == 'prompt.submit') cancel.cancel();
        return gateway.defaults(method, params);
      };
      await stream(() {}, cancelToken: cancel);
      await _settle();

      check(gateway.calls('session.interrupt')).isEmpty();
      check(gateway.calls('prompt.cancel').single['admission_id'])
          .equals('adm-1');
    });

    // Nothing was admitted, yet the reply stayed open as if generating.
    test('a prompt that only ended a voice chat ends its reply', () async {
      gateway.handler = (method, params) => method == 'prompt.submit'
          ? {'voice_stopped': true}
          : gateway.defaults(method, params);
      final events = await stream(() {});

      check(started.promptAccepted!() || started.promptUnsure!()).isFalse();
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.last).isA<HermesRunDone>();
      check(
        service.turnStateFor('local-1'),
      ).not((it) => it.equals(HermesDesktopTurnState.running));
    });

    // Sent again after a lost answer, the submit came back as a stop phrase
    // or a prompt a restart cut off, and the reply waited for good.
    for (final (name, answer) in [
      ('only ended a voice chat', <String, Object?>{'voice_stopped': true}),
      (
        'a restart cut off',
        <String, Object?>{'admission_id': 'adm-1', 'status': 'unknown'},
      ),
    ]) {
      test('a resent prompt that $name ends its reply', () async {
        var submits = 0;
        gateway.handler = (method, params) {
          if (method == 'prompt.submit' && submits++ == 0) {
            scheduleMicrotask(
              () => gateway.incoming.addError(StateError('dropped')),
            );
            return _Authority.silent;
          }
          if (method == 'prompt.submit') return answer;
          return gateway.defaults(method, params);
        };
        final events = await stream(() {});

        check(gateway.calls('prompt.submit')).length.equals(2);
        check(events.last).isA<HermesRunDone>();
        if (answer['status'] == 'unknown') {
          check(events.whereType<HermesRunError>().single.code)
              .equals(AnswerErrorCode.hermesUnsure);
        } else {
          check(events.whereType<HermesRunError>()).isEmpty();
        }
      });
    }

    test('a queued prompt cancelled elsewhere ends its reply', () async {
      final events = await stream(() {
        // Hermes settles a queued admission with only this completion: no
        // idle follows while the turn ahead of it runs.
        gateway.event('message.complete', {
          'outcome': 'cancelled',
        }, admission: 'adm-1');
      });

      check(events.whereType<HermesRunError>().single.code)
          .equals(AnswerErrorCode.cutOff);
      check(events.last).isA<HermesRunDone>();
    });

    // Hermes reports a run stopped part way as `cancelled` too, with status
    // `interrupted`; it was not a prompt cancelled before it ran.
    test('a run stopped part way is not reported as never run', () async {
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        gateway.event('message.complete', {
          'text': 'Partial answer',
          'outcome': 'cancelled',
          'status': 'interrupted',
        }, admission: 'adm-1');
        gateway.event('session.info', {'running': false}, admission: 'adm-1');
      });

      check(events.whereType<HermesRunError>()).isEmpty();
      check(
        events.whereType<HermesFinalOutput>().single.text,
      ).equals('Partial answer');
      check(events.last).isA<HermesRunDone>();
    });

    test('a reply finished while the socket was down ends on reconnect, '
        'though a later prompt runs', () async {
      var dropped = false;
      gateway.handler = (method, params) {
        if (method == 'session.resume' && dropped) {
          // The prompt queued behind this one runs now.
          return {...gateway.snapshot('local-1'), 'running': true};
        }
        if (method == 'prompt.receipt') {
          return {'admission_id': params['admission_id'], 'status': 'terminal'};
        }
        return gateway.defaults(method, params);
      };
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        dropped = true;
        gateway.incoming.addError(StateError('gone'));
      });

      check(gateway.calls('prompt.receipt').single).deepEquals({
        'profile': 'default',
        'session_id': 'local-1',
        'admission_id': 'adm-1',
      });
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.last).isA<HermesRunDone>();
    });

    // A receipt Hermes cannot give left the turn open for good: the idle of
    // the prompt running ahead cannot end it.
    test('a receipt Hermes cannot give is asked again, then reported',
        () async {
      var dropped = false;
      gateway.handler = (method, params) {
        if (method == 'session.resume' && dropped) {
          return {...gateway.snapshot('local-1'), 'running': true};
        }
        if (method == 'prompt.receipt') {
          throw const _Refusal(-32000, 'storage_unavailable');
        }
        return gateway.defaults(method, params);
      };
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        dropped = true;
        gateway.incoming.addError(StateError('gone'));
      });

      check(gateway.calls('prompt.receipt')).length.equals(3);
      check(events.whereType<HermesRunError>().single.code)
          .equals(AnswerErrorCode.hermesUnsure);
      check(events.last).isA<HermesRunDone>();
    });

    // An idle session said nothing about a prompt queued or cut off by a
    // restart: the turn ended as if it had run.
    test('an idle session after a reconnect ends the turn only by its '
        'receipt', () async {
      var dropped = false;
      var status = 'queued';
      gateway.handler = (method, params) {
        if (method == 'session.resume' && dropped) {
          return {...gateway.snapshot('local-1'), 'running': false};
        }
        if (method == 'prompt.receipt') {
          return {'admission_id': params['admission_id'], 'status': status};
        }
        return gateway.defaults(method, params);
      };
      final response = await service.streamDesktopResponse(
        HermesChatInput.text('hello'),
        sessionId: 'local-1',
        options: const HermesDesktopSessionOptions(),
      );
      final events = <HermesRunEvent>[];
      final done = Completer<void>();
      response.events.listen(events.add, onDone: done.complete);
      await _settle();
      dropped = true;
      gateway.incoming.addError(StateError('gone'));
      await _settle();
      // Still queued: the turn waits for it.
      check(done.isCompleted).isFalse();

      status = 'unknown';
      gateway.incoming.addError(StateError('gone again'));
      await done.future.timeout(const Duration(seconds: 5));
      check(events.whereType<HermesRunError>().single.code)
          .equals(AnswerErrorCode.hermesUnsure);
    });

    test('a receipt given on a second try settles the turn', () async {
      var dropped = false;
      var receipts = 0;
      gateway.handler = (method, params) {
        if (method == 'session.resume' && dropped) {
          return {...gateway.snapshot('local-1'), 'running': true};
        }
        if (method == 'prompt.receipt') {
          if (++receipts == 1) {
            throw const _Refusal(-32000, 'storage_unavailable');
          }
          return {'admission_id': params['admission_id'], 'status': 'terminal'};
        }
        return gateway.defaults(method, params);
      };
      final events = await stream(() {
        gateway.event('message.start', {}, admission: 'adm-1');
        dropped = true;
        gateway.incoming.addError(StateError('gone'));
      });

      check(receipts).equals(2);
      check(events.whereType<HermesRunError>()).isEmpty();
      check(events.last).isA<HermesRunDone>();
    });

    test('images are named on the submit and PDFs staged as files', () async {
      gateway.handler = (method, params) => switch (method) {
        'image.attach_bytes' => {
          'attached': true,
          'path': '/staged/upload.png',
          'mime': 'image/png',
        },
        'file.attach' => {
          'attached': true,
          'ref_text': '@file:/staged/${params['name']}',
        },
        _ => gateway.defaults(method, params),
      };
      await stream(
        () {
          gateway.event('message.start', {}, admission: 'adm-1');
          gateway.event('session.info', {'running': false}, admission: 'adm-1');
        },
        input: HermesChatInput.multimodal([
          HermesInputTextPart('look'),
          HermesInputImagePart('data:image/png;base64,AAAA'),
          HermesInputFilePart(
            filename: 'notes.pdf',
            mediaType: 'application/pdf',
            base64Data: 'JVBERi0=',
          ),
        ]),
      );

      check(gateway.calls('pdf.attach')).isEmpty();
      check(gateway.calls('file.attach').single['name']).equals('notes.pdf');
      final submit = gateway.calls('prompt.submit').single;
      check(submit['attachments'] as List).deepEquals([
        {'path': '/staged/upload.png', 'mime': 'image/png'},
      ]);
      check(submit['text'] as String).contains('@file:/staged/notes.pdf');
      check(gateway.calls('image.detach')).isEmpty();
    });

    // Staged without a type, the image was left off the submit's
    // attachments and the prompt went out without it, unannounced.
    test('an image staged without a type is not sent without it', () async {
      gateway.handler = (method, params) => switch (method) {
        'image.attach_bytes' => {
          'attached': true,
          'path': '/staged/upload.png',
        },
        _ => gateway.defaults(method, params),
      };
      await check(
        stream(
          () {},
          input: HermesChatInput.multimodal([
            HermesInputTextPart('look'),
            HermesInputImagePart('data:image/png;base64,AAAA'),
          ]),
        ),
      ).throws<StateError>();

      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('a slash /model is a session edit', () async {
      final events = await stream(
        () {},
        input: HermesChatInput.text('/model synthetic-model'),
      );

      final edit = gateway.calls('session.mutate').single;
      check(edit['operation']).equals('model');
      check(edit['payload'] as Map).deepEquals({'model': 'synthetic-model'});
      check(edit['expected_revision']).equals(3);
      check(edit['expected_generation']).equals(2);
      check(gateway.calls('slash.exec')).isEmpty();
      check(events.whereType<HermesFinalOutput>().single.text)
          .startsWith('model: ');
    });

    test('a lost slash edit is not sent as a prompt', () async {
      gateway.handler = (method, params) {
        if (method == 'session.mutate') {
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('gone')),
          );
          return _Authority.silent;
        }
        return gateway.defaults(method, params);
      };
      final events = await stream(
        () {},
        input: HermesChatInput.text('/model synthetic-model'),
      );

      check(events.whereType<HermesRunError>()).isNotEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });
  });

  test('a recovered turn is stopped at its generation, read again once '
      'when Hermes moved on', () async {
    final gateway = _Authority();
    var interrupts = 0;
    gateway.handler = (method, params) {
      if (method == 'session.interrupt' && interrupts++ == 0) {
        gateway.generation = 5;
        throw const _Refusal(4001, 'stale_generation', {
          'reason': 'stale_generation',
        });
      }
      return gateway.defaults(method, params);
    };
    final service = _service(gateway);
    await service.createDesktopSession();
    gateway.event('message.start', {}, generation: 4, admission: 'adm-9');
    await _settle();

    await service.interrupt('local-1');

    final sent = gateway.calls('session.interrupt');
    check(sent.map((params) => params['execution_generation']))
        .deepEquals([4, 5]);
  });

  test(
    'steers at the turn\'s generation; an undelivered steer is queued',
    () async {
      final gateway = _Authority();
      gateway.handler = (method, params) => switch (method) {
        'session.steer' => throw const _Refusal(4001, 'execution_not_ready', {
          'reason': 'execution_not_ready',
        }),
        _ => gateway.defaults(method, params),
      };
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/sessions/local-1/messages': (_) => (200, {'messages': []}),
        }),
      );
      await service.createDesktopSession();

      check(await service.steer('local-1', 'be brief')).isFalse();

      check(gateway.calls('session.steer').single['execution_generation'])
          .equals(2);
      final queued = gateway.calls('prompt.submit').single;
      check(queued['queued']).equals(true);
      check(queued['text']).equals('be brief');
      check(queued['submission_id'] as String?).isNotNull().isNotEmpty();
    },
  );

  // A plain rejection may come after delivery (an acknowledgement that timed
  // out): it was reported as queued, though nothing was sent again.
  test('a steer Hermes neither confirms nor denies is reported, not resent',
      () async {
    final gateway = _Authority();
    var delivered = <String, Object?>{};
    gateway.handler = (method, params) => switch (method) {
      'session.steer' => {'status': 'rejected', ...delivered},
      _ => gateway.defaults(method, params),
    };
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) => (200, {'messages': []}),
      }),
    );
    await service.createDesktopSession();

    await check(
      service.steer('local-1', 'be brief'),
    ).throws<HermesSteerUncertain>();
    check(gateway.calls('prompt.submit')).isEmpty();

    delivered = {'delivered': false};
    check(await service.steer('local-1', 'be brief')).isFalse();
    check(gateway.calls('prompt.submit').single['queued']).equals(true);
  });

  // The answer was lost and the transcript did not show the steer: the
  // draft stayed with no warning, inviting a second send of the same text.
  test('a steer whose answer was lost is reported, not resent', () async {
    final gateway = _Authority();
    gateway.handler = (method, params) {
      if (method == 'session.steer') {
        scheduleMicrotask(() => gateway.incoming.addError(StateError('gone')));
        return _Authority.silent;
      }
      return gateway.defaults(method, params);
    };
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) => (200, {'messages': []}),
      }),
    );
    await service.createDesktopSession();

    await check(
      service.steer('local-1', 'be brief'),
    ).throws<HermesSteerUncertain>();
    check(gateway.calls('session.steer')).length.equals(1);
    check(gateway.calls('prompt.submit')).isEmpty();
  });

  // A stop phrase sent as a steer ends the voice chat; it was reported as an
  // unconfirmed steer and kept in the composer.
  test('a steer that only ended a voice chat is done', () async {
    final gateway = _Authority();
    gateway.handler = (method, params) => method == 'session.steer'
        ? {'voice_stopped': true}
        : gateway.defaults(method, params);
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) => (200, {'messages': []}),
      }),
    );
    await service.createDesktopSession();

    check(await service.steer('local-1', 'stop')).isTrue();
    check(gateway.calls('prompt.submit')).isEmpty();
  });

  test('renames, branches and switches models as fenced edits', () async {
    final gateway = _Authority();
    var conflicted = false;
    gateway.handler = (method, params) {
      if (method == 'session.mutate' &&
          params['operation'] == 'rename' &&
          !conflicted) {
        conflicted = true;
        // A turn moved the revision on; the refusal names the new one.
        throw const _Refusal(4001, 'revision_conflict', {
          'reason': 'revision_conflict',
          'revision': 7,
          'execution_generation': 2,
        });
      }
      return gateway.defaults(method, params);
    };
    final service = _service(gateway);
    await service.createDesktopSession();

    await service.renameSession('local-1', 'Renamed');
    final renames = gateway.calls('session.mutate');
    check(renames.map((p) => p['expected_revision'])).deepEquals([3, 7]);
    check(renames.last['payload'] as Map).deepEquals({'title': 'Renamed'});
    check(renames.last.containsKey('expected_generation')).isFalse();
    check(renames.last['request_id'])
        .not((it) => it.equals(renames.first['request_id']));

    final branch = await service.forkSession('local-1');
    check(branch).equals('local-branch');
    final branchEdit = gateway.calls('session.mutate').last;
    check(branchEdit['operation']).equals('branch');
    check(branchEdit['expected_generation']).equals(2);

    final response = await service.streamDesktopResponse(
      HermesChatInput.text('switch'),
      sessionId: 'local-1',
      options: const HermesDesktopSessionOptions(
        model: 'other-model',
        provider: 'synthetic-provider',
      ),
    );
    final events = response.events.toList();
    await _settle();
    gateway.event('message.start', {}, admission: 'adm-1');
    gateway.event('session.info', {'running': false}, admission: 'adm-1');
    await events.timeout(const Duration(seconds: 5));
    final model = gateway.calls('session.mutate').last;
    check(model['operation']).equals('model');
    check(model['payload'] as Map)
        .deepEquals({'model': 'other-model', 'provider': 'synthetic-provider'});
    check(
      gateway.calls('config.set').where((params) => params['key'] == 'model'),
    ).isEmpty();
    check(gateway.calls('session.title')).isEmpty();
  });

  test('a model switch held for a confirmation sends nothing', () async {
    final gateway = _Authority();
    gateway.handler = (method, params) {
      if (method == 'session.mutate' && params['operation'] == 'model') {
        // The owner wrote nothing: the chat is still on its old model.
        return {
          'session_id': params['session_id'],
          'operation': 'model',
          'status': 'confirmation_required',
          'confirm': 'confirm-token-1',
          'confirm_message': 'This model costs more per message.',
          'revision': gateway.revision,
          'execution_generation': gateway.generation,
        };
      }
      return gateway.defaults(method, params);
    };
    final service = _service(gateway);
    await service.createDesktopSession();
    Future<HermesResponseStream> send() => service.streamDesktopResponse(
      HermesChatInput.text('hello'),
      sessionId: 'local-1',
      options: const HermesDesktopSessionOptions(model: 'pricier-model'),
    );

    await check(send()).throws<HermesModelSwitchHeld>(
      (it) => it.has((error) => error.message, 'message')
        ..contains('pricier-model')
        ..contains('This model costs more per message.'),
    );
    // Not taken as applied: the next send asks again.
    await check(send()).throws<HermesModelSwitchHeld>();

    check(gateway.calls('prompt.submit')).isEmpty();
    check(
      gateway.calls('session.mutate').where(
        (params) => params['operation'] == 'model',
      ),
    ).length.equals(2);
  });

  group('a model switch held for a confirmation, asked', () {
    /// Holds a switch to `pricier-model` until it carries the token, unless
    /// [holdAgain] (the session changed before the confirmation landed).
    /// With [failFast], setting the fast tier fails.
    _Authority holding({bool holdAgain = false, bool failFast = false}) {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (failFast && method == 'config.set' && params['key'] == 'fast') {
          throw const _Refusal(-32000, 'storage_unavailable');
        }
        final payload = params['payload'];
        if (method == 'session.mutate' &&
            params['operation'] == 'model' &&
            payload is Map &&
            payload['model'] == 'pricier-model' &&
            (holdAgain || payload['confirm'] != 'confirm-token-1')) {
          return {
            'session_id': params['session_id'],
            'operation': 'model',
            'status': 'confirmation_required',
            'confirm': 'confirm-token-1',
            // Hermes' resolved name for it, which the question must not
            // show: the confirmed resend names the chat's own choice.
            'target_model': 'pricier-model-resolved',
            'target_provider': 'synthetic-provider',
            'confirm_message': 'This model costs more per message.',
            'revision': gateway.revision,
            'execution_generation': gateway.generation,
          };
        }
        return gateway.defaults(method, params);
      };
      return gateway;
    }

    Future<HermesResponseStream> send(
      HermesDesktopApiService service,
      String model, {
      bool? fast,
      CancelToken? cancelToken,
    }) => service.streamDesktopResponse(
      HermesChatInput.text('hello'),
      sessionId: 'local-1',
      options: HermesDesktopSessionOptions(
        model: model,
        provider: 'synthetic-provider',
        fast: fast,
      ),
      cancelToken: cancelToken,
    );

    test('switches once confirmed, then sends', () async {
      final gateway = holding();
      final asked = <HermesHeldModelSwitch>[];
      final service = _service(
        gateway,
        confirmModelSwitch: (held) async {
          asked.add(held);
          return true;
        },
      );
      await service.createDesktopSession();

      await send(service, 'pricier-model');

      check(asked).length.equals(1);
      check(asked.single.model).equals('pricier-model');
      check(asked.single.provider).equals('synthetic-provider');
      check(
        asked.single.reason,
      ).equals('This model costs more per message.');
      final switches = gateway
          .calls('session.mutate')
          .where((params) => params['operation'] == 'model')
          .map((params) => params['payload'] as Map)
          .toList();
      check(switches.last).deepEquals({
        'model': 'pricier-model',
        'provider': 'synthetic-provider',
        'confirm': 'confirm-token-1',
      });
      check(gateway.calls('prompt.submit')).length.equals(1);
    });

    test('keeps the current model when declined, and sends nothing', () async {
      final gateway = holding();
      final service = _service(
        gateway,
        confirmModelSwitch: (_) async => false,
      );
      // The model the chat was made with: the chat returns to it.
      await service.createDesktopSession(
        options: const HermesDesktopSessionOptions(
          model: 'other-model',
          provider: 'synthetic-provider',
        ),
      );
      final submitted = gateway.calls('prompt.submit').length;

      await check(send(service, 'pricier-model')).throws<
        HermesModelSwitchDeclined
      >(
        (it) => it
          ..has((error) => error.model, 'model').equals('pricier-model')
          ..has(
            (error) => error.previousModel,
            'previousModel',
          ).equals('other-model')
          ..has(
            (error) => error.previousProvider,
            'previousProvider',
          ).equals('synthetic-provider'),
      );

      check(gateway.calls('prompt.submit')).length.equals(submitted);
      check(
        gateway
            .calls('session.mutate')
            .where((params) => (params['payload'] as Map?)?['confirm'] != null),
      ).isEmpty();
    });

    // Kept once the switch applied: a later option that failed left the
    // record on the model before.
    test('returns to a model set before a later option failed', () async {
      final gateway = holding(failFast: true);
      final service = _service(
        gateway,
        confirmModelSwitch: (_) async => false,
      );
      await service.createDesktopSession();
      await check(send(service, 'other-model', fast: true)).throws<Object>();

      await check(send(service, 'pricier-model')).throws<
        HermesModelSwitchDeclined
      >(
        (it) => it
            .has((error) => error.previousModel, 'previousModel')
            .equals('other-model'),
      );
    });

    test('refuses as before when nobody could be asked', () async {
      final gateway = holding();
      final service = _service(gateway, confirmModelSwitch: (_) async => null);
      await service.createDesktopSession();

      await check(
        send(service, 'pricier-model'),
      ).throws<HermesModelSwitchHeld>();
    });

    // Stopped while the question was open, a send must not switch the chat
    // to the held model when the answer comes.
    test('switches nothing for a send stopped while asking', () async {
      final gateway = holding();
      final cancelToken = CancelToken();
      final service = _service(
        gateway,
        confirmModelSwitch: (_) async {
          cancelToken.cancel('stopped');
          return true;
        },
      );
      await service.createDesktopSession();

      await check(
        send(service, 'pricier-model', cancelToken: cancelToken),
      ).throws<DioException>();
      check(
        gateway
            .calls('session.mutate')
            .where((params) => (params['payload'] as Map?)?['confirm'] != null),
      ).isEmpty();
      check(gateway.calls('prompt.submit')).isEmpty();
    });

    test('refuses as before when held again once confirmed', () async {
      final gateway = holding(holdAgain: true);
      final service = _service(
        gateway,
        confirmModelSwitch: (_) async => true,
      );
      await service.createDesktopSession();

      await check(
        send(service, 'pricier-model'),
      ).throws<HermesModelSwitchHeld>();
      check(gateway.calls('prompt.submit')).isEmpty();
    });
  });

  test('a create that retries a lost one is that create alone', () async {
    final gateway = _Authority();
    var creates = 0;
    gateway.handler = (method, params) {
      if (method == 'session.create' && creates++ == 0) {
        scheduleMicrotask(() => gateway.incoming.addError(StateError('gone')));
        return _Authority.silent;
      }
      return gateway.defaults(method, params);
    };
    final service = _service(gateway);

    await check(service.createDesktopSession()).throws<Object>();
    // Two new chats with the same options start together.
    await Future.wait([
      service.createDesktopSession(),
      service.createDesktopSession(),
    ]);

    final ids = [
      for (final create in gateway.calls('session.create'))
        create['request_id'],
    ];
    check(ids).length.equals(3);
    // One of them retries the lost create; the other is a create of its
    // own.
    check(ids.where((id) => id == ids.first)).length.equals(2);
  });

  test('deleting a chat detaches from it instead of closing it', () async {
    final gateway = _Authority();
    final rest = _Rest({
      'GET /api/sessions/local-1/mutation-snapshot': (_) => (
        200,
        {
          'session_id': 'local-1',
          'exists': true,
          'runtime_revision': 3,
          'runtime_generation': 2,
        },
      ),
      'DELETE /api/sessions/local-1': (_) => (200, {'ok': true}),
    });
    final service = _service(gateway, rest: rest);
    await service.createDesktopSession();

    await service.deleteSession('local-1');

    check(gateway.calls('session.close')).isEmpty();
    check(gateway.calls('session.detach').single).deepEquals({
      'profile': 'default',
      'session_id': 'local-1',
      'subscription_id': 'sub-local-1',
    });
    check(rest.requests).contains('DELETE /api/sessions/local-1');
  });

  // A chat made before the gateway kept sessions itself has no owner there.
  // Hermes refuses its edits over REST (403) and takes them on the socket.
  group('an edit of a chat with no owner yet', () {
    final deletes = <Map<String, String>>[];
    var deleteStatus = 403;
    setUp(() {
      deletes.clear();
      deleteStatus = 403;
    });
    _Rest refusing() => _Rest({
      'GET /api/sessions/old-1/mutation-snapshot': (_) => (
        200,
        {'exists': true, 'runtime_revision': 0, 'runtime_generation': 0},
      ),
      'PATCH /api/sessions/old-1': (_) => (403, {'detail': 'permission_denied'}),
      'DELETE /api/sessions/old-1': (request) {
        deletes.add(request.uri.queryParameters);
        return (deleteStatus, {'detail': 'permission_denied'});
      },
    });

    for (final (name, edit, payload) in [
      (
        'pinned',
        (HermesDesktopApiService service) =>
            service.setSessionFlags('old-1', pinned: true),
        {'pinned': true},
      ),
      (
        'archived and unpinned',
        (HermesDesktopApiService service) =>
            service.setSessionFlags('old-1', archived: true, pinned: false),
        {'archived': true, 'pinned': false},
      ),
    ]) {
      test('goes over the socket: $name', () async {
        final gateway = _Authority();
        await edit(_service(gateway, rest: refusing()));

        final sent = gateway.calls('session.mutate').single;
        check(sent.remove('request_id') as String?).isNotNull().isNotEmpty();
        check(sent).deepEquals({
          'session_id': 'old-1',
          'operation': 'sidebar',
          'payload': payload,
          'expected_revision': 0,
          'expected_generation': 0,
          'profile': 'default',
        });
        // The chat is changed, not opened.
        check(gateway.calls('session.resume')).isEmpty();
      });
    }

    test('a delete is repeated over REST, where Hermes removes the '
        "chat's files", () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.mutate') deleteStatus = 200;
        return gateway.defaults(method, params);
      };
      await _service(gateway, rest: refusing()).deleteSession('old-1');

      final sent = gateway.calls('session.mutate').single;
      check(sent['operation']).equals('delete');
      check(sent['payload']).isA<Map>().isEmpty();
      check([
        for (final query in deletes) query['request_id'],
      ]).deepEquals([sent['request_id'], sent['request_id']]);
    });

    test('a chat deleted on the socket is deleted, whatever the repeat '
        'answers', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.mutate') deleteStatus = 500;
        return gateway.defaults(method, params);
      };
      await _service(gateway, rest: refusing()).deleteSession('old-1');

      check(deletes).length.equals(2);
    });

    for (final (answer, status, deleted) in [
      ('says it was done', 200, true),
      ('refuses it again', 403, false),
      ('fails', 500, false),
    ]) {
      test('a delete whose answer is lost on the socket is repeated over REST, '
          'which $answer', () async {
        final gateway = _Authority();
        gateway.handler = (method, params) {
          if (method != 'session.mutate') {
            return gateway.defaults(method, params);
          }
          deleteStatus = status;
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('gone')),
          );
          return _Authority.silent;
        };
        final done = _service(gateway, rest: refusing()).deleteSession('old-1');
        if (deleted) {
          await done;
        } else {
          await check(done).throws<HermesDesktopRpcException>(
            (it) => it
                .has((error) => error.deliveryAmbiguous, 'ambiguous')
                .isTrue(),
          );
        }

        final sent = gateway.calls('session.mutate').single;
        check([
          for (final query in deletes) query['request_id'],
        ]).deepEquals([sent['request_id'], sent['request_id']]);
      });
    }

    test('an edit whose answer is lost on the socket fails, and is not '
        'repeated', () async {
      final gateway = _Authority();
      final rest = refusing();
      gateway.handler = (method, params) {
        if (method != 'session.mutate') return gateway.defaults(method, params);
        scheduleMicrotask(() => gateway.incoming.addError(StateError('gone')));
        return _Authority.silent;
      };
      await check(
        _service(gateway, rest: rest).setSessionFlags('old-1', pinned: true),
      ).throws<HermesDesktopRpcException>();
      check(
        rest.requests.where((it) => it == 'PATCH /api/sessions/old-1'),
      ).length.equals(1);
    });

    test('refused on the socket too, it fails', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) => method == 'session.mutate'
          ? throw const _Refusal(4003, 'permission_denied')
          : gateway.defaults(method, params);
      final service = _service(gateway, rest: refusing());

      await check(
        service.setSessionFlags('old-1', pinned: true),
      ).throws<HermesDesktopRpcException>();
      await check(
        service.deleteSession('old-1'),
      ).throws<HermesDesktopRpcException>();
      check(deletes).length.equals(1);
    });

    test('an older dashboard has no such call: its refusal stands', () async {
      final gateway = _Authority()..readyPayload = const {};

      await check(
        _service(
          gateway,
          rest: refusing(),
        ).setSessionFlags('old-1', pinned: true),
      ).throws<DioException>();
      check(gateway.calls('session.mutate')).isEmpty();
    });
  });

  test('a lost edit is retried only until another edit is made', () async {
    final gateway = _Authority();
    var lose = true;
    gateway.handler = (method, params) {
      if (method == 'session.mutate' && lose) {
        lose = false;
        scheduleMicrotask(() => gateway.incoming.addError(StateError('gone')));
        return _Authority.silent;
      }
      return gateway.defaults(method, params);
    };
    final service = _service(gateway);
    await service.createDesktopSession();

    await check(service.renameSession('local-1', 'Alpha')).throws<Object>();
    await service.renameSession('local-1', 'Beta');
    await service.renameSession('local-1', 'Alpha');
    lose = true;
    await check(service.renameSession('local-1', 'Gamma')).throws<Object>();
    await service.renameSession('local-1', 'Gamma');

    final ids = [
      for (final edit in gateway.calls('session.mutate')) edit['request_id'],
    ];
    check(ids).length.equals(5);
    // After Beta, Alpha again is new work, not the lost request ...
    check(ids[2]).not((it) => it.equals(ids[0]));
    // ... while a retry right after a loss is the same request.
    check(ids[4]).equals(ids[3]);
  });

  test('a chat left before a failed delete is attached again', () async {
    final gateway = _Authority();
    final rest = _Rest({
      'GET /api/sessions/local-1/mutation-snapshot': (_) => (
        200,
        {
          'session_id': 'local-1',
          'exists': true,
          'runtime_revision': 3,
          'runtime_generation': 2,
        },
      ),
      'DELETE /api/sessions/local-1': (_) => (500, {'detail': 'busy'}),
    });
    final service = _service(gateway, rest: rest);
    await service.createDesktopSession();

    await check(service.deleteSession('local-1')).throws<Object>();
    check(gateway.calls('session.detach')).length.equals(1);
    final resumes = gateway.calls('session.resume').length;
    await service.renameSession('local-1', 'Kept');

    check(gateway.calls('session.resume')).length.equals(resumes + 1);
  });

  test('a chat whose detach failed is attached again after a failed delete',
      () async {
    final gateway = _Authority();
    gateway.handler = (method, params) {
      // Hermes may have dropped the subscription before this answer.
      if (method == 'session.detach') {
        throw const _Refusal(5000, 'timeout');
      }
      return gateway.defaults(method, params);
    };
    final rest = _Rest({
      'GET /api/sessions/local-1/mutation-snapshot': (_) => (
        200,
        {
          'session_id': 'local-1',
          'exists': true,
          'runtime_revision': 3,
          'runtime_generation': 2,
        },
      ),
      'DELETE /api/sessions/local-1': (_) => (500, {'detail': 'busy'}),
    });
    final service = _service(gateway, rest: rest);
    await service.createDesktopSession();

    await check(service.deleteSession('local-1')).throws<Object>();
    final resumes = gateway.calls('session.resume').length;
    await service.renameSession('local-1', 'Kept');

    check(gateway.calls('session.resume')).length.equals(resumes + 1);
  });

  group('decisions', () {
    test('answers an approval by its prompt and generation', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      gateway.event('approval.request', {
        'kind': 'approval',
        'prompt_id': 'prompt-a',
        'execution_generation': 2,
        'command': 'rm -rf build',
        'choices': ['once', 'deny', 'session', 'always'],
      }, seq: 9);
      await _settle();

      await check(
        service.resolveApprovalChoice(
          '',
          storedSessionId: 'local-1',
          approvalId: 'prompt-a',
          choice: 'once',
          stillValid: () => false,
        ),
      ).throws<HermesDecisionAnswerWithdrawn>();
      check(gateway.calls('approval.respond')).isEmpty();

      await service.resolveApprovalChoice(
        '',
        storedSessionId: 'local-1',
        approvalId: 'prompt-a',
        choice: 'once',
      );

      check(gateway.calls('approval.respond').single).deepEquals({
        'profile': 'default',
        'session_id': 'local-1',
        'execution_generation': 2,
        'prompt_id': 'prompt-a',
        'choice': 'once',
      });
      check(gateway.calls('request.answer')).isEmpty();
    });

    test('a question listed only by a snapshot is answered too', () async {
      final gateway = _Authority()
        ..prompts = [
          {
            'kind': 'clarify',
            'prompt_id': 'prompt-q',
            'execution_generation': 2,
            'question': 'Which colour?',
            'choices': ['Teal', 'Amber'],
            'multi_select': false,
          },
        ];
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);

      await service.pendingDecisionsForSession('local-1');
      await _settle();
      final card = shown.singleWhere((e) => e.type == 'clarify.request');
      check(card.payload['request_id']).equals('prompt-q');
      check(card.payload['question']).equals('Which colour?');
      await service.respondToDecision(
        runtimeId: 'local-1',
        storedSessionId: 'local-1',
        requestId: 'prompt-q',
        kind: HermesDecisionKind.clarification,
        value: 'Amber',
      );

      check(gateway.calls('clarify.respond').single).deepEquals({
        'profile': 'default',
        'session_id': 'local-1',
        'execution_generation': 2,
        'prompt_id': 'prompt-q',
        'answer': 'Amber',
      });
      check(gateway.calls('clarify.lock')).isEmpty();
    });

    // The transport shortened the question before anything redacted it, so
    // a configured secret cut by the limit was saved in part.
    test('a saved question shows no part of a secret its limit cuts',
        () async {
      // Shown from character 505, past the card's limit, and cut by the
      // parser's limit at 600.
      final secret = 'synthetic-secret-${'0123456789' * 9}';
      final gateway = _Authority();
      final service = _service(gateway, legacyToken: secret);
      await service.createDesktopSession();
      gateway.serverRequest('srq-f7', 'clarify', {
        'session_id': 'local-1',
        'questions': [
          {'qid': 'q0', 'question': '${'w' * 504} $secret?'},
        ],
      });
      await _settle();

      final saved = await service.pendingDecisionsForSession('local-1');
      final record = saved.singleWhere((d) => d.requestId == 'srq-f7');
      check(record.questions.single.text).not((it) => it.contains('synth'));
      check(record.prompt ?? '').not((it) => it.contains('synth'));
    });

    test('answers a whole question form with its response frame', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);
      await service.createDesktopSession();
      gateway.serverRequest('srq-f1', 'clarify', {
        'session_id': 'local-1',
        'questions': [
          {'qid': 'q0', 'question': 'Which colour?', 'choices': ['Teal']},
          {'qid': 'q1', 'question': 'Which sizes?', 'multi_select': true},
          {'qid': 'q2', 'question': 'Anything else?'},
        ],
        'answers': {'q2': 'no'},
      });
      await _settle();

      final form = shown.singleWhere((e) => e.type == 'clarify.request');
      check(form.payload['request_id']).equals('srq-f1');
      check(form.payload['questions'] as List).length.equals(3);
      await service.respondToClarifyForm(
        runtimeId: 'local-1',
        storedSessionId: 'local-1',
        requestId: 'srq-f1',
        answers: const {'q0': 'Teal', 'q1': null},
      );

      check(gateway.sent.last).deepEquals({
        'jsonrpc': '2.0',
        'id': 'srq-f1',
        'result': {
          'answers': {'q0': 'Teal', 'q1': null},
          'outcome': 'submitted',
        },
      });
      check(gateway.calls('request.answer')).isEmpty();
      check(gateway.calls('clarify.lock')).isEmpty();
      check(gateway.calls('clarify.respond')).isEmpty();
    });

    test('a skipped lone question is answered empty', () async {
      final gateway = _Authority()
        ..prompts = [
          {
            'kind': 'clarify',
            'prompt_id': 'prompt-s',
            'execution_generation': 2,
            'question': 'Any notes?',
          },
        ];
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      await _settle();

      await service.respondToClarifyForm(
        runtimeId: 'local-1',
        storedSessionId: 'local-1',
        requestId: 'prompt-s',
        answers: const {'q0': null},
      );

      check(gateway.calls('clarify.respond').single['answer']).equals('');
    });

    // Settled elsewhere first (unlisted, or `already_resolved`): not sent.
    for (final listed in [false, true]) {
      final how = listed ? 'had settled' : 'no longer lists';
      test('a lone question Hermes $how says it was not sent', () async {
        final gateway = _Authority()
          ..prompts = [
            {
              'kind': 'clarify',
              'prompt_id': 'prompt-g',
              'execution_generation': 2,
              'question': 'Any notes?',
            },
          ];
        final service = _service(gateway);
        await service.pendingDecisionsForSession('local-1');
        await _settle();
        gateway
          ..prompts = const []
          ..handler = (method, params) => method == 'clarify.respond'
              ? {'status': 'already_resolved', 'prompt_id': 'prompt-g'}
              : gateway.defaults(method, params);
        if (!listed) gateway.incoming.addError(StateError('gone'));
        await _settle();
        await check(
          service.respondToClarifyForm(
            runtimeId: 'local-1',
            storedSessionId: 'local-1',
            requestId: 'prompt-g',
            answers: const {'q0': 'none'},
          ),
        ).throws<HermesDecisionAlreadySettled>();
        check(gateway.calls('clarify.respond')).length.equals(listed ? 1 : 0);
        final pending = await service.pendingDecisionsForSession('local-1');
        check(pending.where((d) => d.requestId == 'prompt-g')).isEmpty();
      });
    }

    // The socket went before Hermes handled the answer, and another was given
    // elsewhere. Hermes no longer lists the question, says it was resolved, or
    // (legacy) expired: never by which answer.
    for (final wire in ['unlisted', 'resolved', 'legacy']) {
      test('an answer without a reply does not count as the one that settled its '
          'question ($wire)', () async {
        final legacy = wire == 'legacy';
        final gateway = _Authority()
          ..prompts = [
            {
              'kind': 'clarify',
              'prompt_id': 'prompt-g',
              'execution_generation': 2,
              'question': 'Any notes?',
            },
          ];
        if (legacy) gateway.readyPayload = const {};
        final service = _service(gateway);
        if (!legacy) await service.pendingDecisionsForSession('local-1');
        await _settle();
        final method = legacy ? 'request.answer' : 'clarify.respond';
        var asked = 0;
        gateway.handler = (called, params) {
          if (called != method) return gateway.defaults(called, params);
          if (asked++ > 0) {
            return {'status': legacy ? 'expired' : 'already_resolved'};
          }
          if (wire == 'unlisted') gateway.prompts = const [];
          gateway.incoming.addError(StateError('gone'));
          return _Authority.silent;
        };
        Future<void> give(String answer) => service.respondToClarifyForm(
          runtimeId: 'local-1',
          requestId: 'prompt-g',
          answers: {'q0': answer},
        );

        await check(give('none')).throws<HermesDecisionAnswerUncertain>();
        await _settle();
        await check(give('none')).throws<HermesDecisionAlreadySettled>();
        check(asked).equals(wire == 'unlisted' ? 1 : 2);
      });
    }

    test('answers a password request with its response frame', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      gateway.serverRequest('srq-s1', 'sudo', {
        'session_id': 'local-1',
        'command': 'apt update',
      });
      await _settle();

      await service.respondToDecision(
        runtimeId: 'local-1',
        storedSessionId: 'local-1',
        requestId: 'srq-s1',
        kind: HermesDecisionKind.sudo,
        value: 'synthetic-password',
      );

      check(gateway.sent.last).deepEquals({
        'jsonrpc': '2.0',
        'id': 'srq-s1',
        'result': {'value': 'synthetic-password'},
      });
      check(gateway.calls('request.answer')).isEmpty();
    });

    test('a password the socket could not send is not reported', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      gateway.serverRequest('srq-s2', 'sudo', {
        'session_id': 'local-1',
        'command': 'apt update',
      });
      await _settle();
      // The socket drops and comes back; it drops again right after the
      // resume that re-attaches the chat answers.
      gateway.incoming.addError(StateError('gone'));
      await _settle();
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          // One hop later than the reply, so the resume itself succeeds.
          scheduleMicrotask(
            () => scheduleMicrotask(
              () => gateway.incoming.addError(StateError('gone again')),
            ),
          );
        }
        return gateway.defaults(method, params);
      };

      await check(
        service.respondToDecision(
          runtimeId: 'local-1',
          storedSessionId: 'local-1',
          requestId: 'srq-s2',
          kind: HermesDecisionKind.sudo,
          value: 'synthetic-password',
        ),
      ).throws<StateError>();
      check(gateway.sent.where((frame) => frame['id'] == 'srq-s2')).isEmpty();
    });

    test('a form the socket could not send stays open', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      gateway.serverRequest('srq-c9', 'clarify', {
        'session_id': 'local-1',
        'questions': [
          {'qid': 'q0', 'question': 'Which colour?'},
        ],
      });
      await _settle();
      gateway.incoming.addError(StateError('gone'));
      await _settle();
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          scheduleMicrotask(
            () => scheduleMicrotask(
              () => gateway.incoming.addError(StateError('gone again')),
            ),
          );
        }
        return gateway.defaults(method, params);
      };

      // Reported as sent, the card would close on answers Hermes never got.
      await check(
        service.respondToClarifyForm(
          runtimeId: 'local-1',
          storedSessionId: 'local-1',
          requestId: 'srq-c9',
          answers: const {'q0': 'Teal'},
        ),
      ).throws<StateError>();
      check(gateway.sent.where((frame) => frame['id'] == 'srq-c9')).isEmpty();
    });

    test('one settled while the socket was down closes on resume', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);
      await service.createDesktopSession();
      gateway.event('approval.request', {
        'kind': 'approval',
        'prompt_id': 'prompt-b',
        'execution_generation': 2,
        'command': 'rm -rf build',
        'choices': ['once', 'deny'],
      }, seq: 4);
      await _settle();
      check(
        (await service.pendingDecisionsForSession('local-1')).map(
          (decision) => decision.requestId,
        ),
      ).deepEquals(['prompt-b']);

      // Answered on another device while this socket was down.
      gateway.incoming.addError(StateError('gone'));
      await _settle();
      final pending = await service.pendingDecisionsForSession('local-1');
      await _settle();

      check(pending).isEmpty();
      check(
        shown.where((e) => e.type == 'approval.expire').map(
          (e) => e.payload['request_id'],
        ),
      ).deepEquals(['prompt-b']);
    });

    test('one settled while the app was closed is not shown again', () async {
      final first = _Authority();
      final before = _service(first);
      await before.createDesktopSession();
      first.event('approval.request', {
        'kind': 'approval',
        'prompt_id': 'prompt-c',
        'execution_generation': 2,
        'command': 'rm -rf build',
        'choices': ['once', 'deny'],
      }, seq: 4);
      await _settle();
      check(await before.pendingDecisionsForSession('local-1')).length
          .equals(1);
      before.close();

      // A new start: the snapshot no longer lists the approval.
      final after = _service(_Authority());

      check(await after.pendingDecisionsForSession('local-1')).isEmpty();
    });

    test('one settled while its snapshot was read is not shown', () async {
      final gateway = _Authority()
        ..prompts = [
          {
            'kind': 'clarify',
            'prompt_id': 'prompt-s',
            'execution_generation': 2,
            'question': 'Which colour?',
            'choices': ['Teal', 'Amber'],
            'multi_select': false,
          },
        ];
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          // Answered on another device while the snapshot was read: the
          // snapshot still lists it.
          gateway.event('clarify.settled', {'prompt_id': 'prompt-s'});
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);

      final pending = await service.pendingDecisionsForSession('local-1');
      await _settle();

      check(pending).isEmpty();
      check(shown.where((e) => e.type == 'clarify.request')).isEmpty();
    });

    test('a form settled elsewhere leaves when the snapshot drops it',
        () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      gateway.serverRequest('srq-f9', 'clarify', {
        'session_id': 'local-1',
        'questions': [
          {'qid': 'q0', 'question': 'Which colour?'},
        ],
      });
      await _settle();
      check(
        (await service.pendingDecisionsForSession('local-1')).map(
          (decision) => decision.requestId,
        ),
      ).contains('srq-f9');

      // Answered on another device while this socket was down: the
      // snapshot no longer lists it.
      gateway.handler = (method, params) => method == 'session.resume'
          ? {...gateway.snapshot('local-1'), 'open_requests': <Object>[]}
          : gateway.defaults(method, params);
      gateway.incoming.addError(StateError('gone'));
      await _settle();
      await service.pendingDecisionsForSession('local-1');
      await _settle();

      check(
        (await service.pendingDecisionsForSession('local-1')).map(
          (decision) => decision.requestId,
        ),
      ).not((it) => it.contains('srq-f9'));
    });

    test('one opened while its snapshot was read stays open', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          // Asked while the snapshot was read: the snapshot predates it.
          gateway.event('approval.request', {
            'kind': 'approval',
            'prompt_id': 'prompt-new',
            'execution_generation': 2,
            'command': 'make release',
            'choices': ['once', 'deny'],
          }, seq: 7);
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);

      final pending = await service.pendingDecisionsForSession('local-1');
      await _settle();

      check(shown.where((e) => e.type == 'approval.expire')).isEmpty();
      check(
        (await service.pendingDecisionsForSession('local-1')).map(
          (decision) => decision.requestId,
        ),
      ).contains('prompt-new');
      check(pending).isNotNull();
    });

    test('one listed past the shown cards can still be answered', () async {
      final gateway = _Authority()
        ..prompts = [
          for (var n = 1; n <= 33; n++)
            {
              'kind': 'approval',
              'prompt_id': 'prompt-$n',
              'execution_generation': 2,
              'command': 'make step-$n',
              'choices': ['once', 'deny'],
            },
        ];
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);

      await service.pendingDecisionsForSession('local-1');
      await _settle();
      check(shown.where((e) => e.type == 'approval.request')).length.equals(32);

      await service.resolveApprovalChoice(
        '',
        storedSessionId: 'local-1',
        approvalId: 'prompt-33',
        choice: 'once',
      );

      check(gateway.calls('approval.respond').single['prompt_id'])
          .equals('prompt-33');
    });

    test('a snapshot past the replay bound keeps every listed one', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      final shown = <HermesDesktopEvent>[];
      service.rpc.events.listen(shown.add);
      await service.createDesktopSession();
      Map<String, Object?> approval(int n) => {
        'kind': 'approval',
        'prompt_id': 'prompt-$n',
        'execution_generation': 2,
        'command': 'make step-$n',
        'choices': ['once', 'deny'],
      };
      gateway.event('approval.request', approval(33), seq: 4);
      await _settle();
      // Thirty-three open: the one asked live is listed last.
      gateway.prompts = [for (var n = 1; n <= 33; n++) approval(n)];

      gateway.incoming.addError(StateError('gone'));
      await _settle();
      final pending = await service.pendingDecisionsForSession('local-1');
      await _settle();

      check(
        shown.where((e) => e.type == 'approval.expire').map(
          (e) => e.payload['request_id'],
        ),
      ).isEmpty();
      check(pending.map((decision) => decision.requestId)).contains(
        'prompt-33',
      );
    });
  });

  group('plans', () {
    Map<String, Object?> plan(int revision, List<String> statuses) => {
      'revision': revision,
      'todos': [
        for (final (index, status) in statuses.indexed)
          {'id': 't$index', 'content': 'Step $index', 'status': status},
      ],
    };

    test('a resume restores the chat\'s plan', () async {
      final gateway = _Authority()
        ..todoState = plan(3, ['completed', 'in_progress', 'pending']);
      final service = _service(gateway);

      await service.pendingDecisionsForSession('local-1');

      final restored = service.todoStateFor('local-1')!;
      check(restored.revision).equals(3);
      check(restored.done).equals(1);
      check(restored.current!.content).equals('Step 1');
    });

    test('live updates replace the plan, never with an older one', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();
      final seen = <int?>[];
      final sub = service
          .todoStatesFor('local-1')
          .listen((state) => seen.add(state?.revision));
      addTearDown(sub.cancel);

      gateway.event('tool.complete', {
        'name': 'todo',
        ...plan(1, ['in_progress', 'pending']),
      });
      gateway.event('todo.updated', plan(1, ['in_progress', 'pending']));
      gateway.event('todo.updated', plan(2, ['completed', 'in_progress']));
      // A late frame from before is not news.
      gateway.event('todo.updated', plan(1, ['pending', 'pending']));
      // Another chat's plan stays with that chat.
      gateway.event(
        'todo.updated',
        plan(9, ['pending']),
        session: 'local-other',
      );
      await _settle();

      check(seen).deepEquals([null, 1, 1, 2]);
      check(service.todoStateFor('local-1')!.done).equals(1);
    });

    test('the open chat\'s plan is provided live', () async {
      final gateway = _Authority()..todoState = plan(1, ['in_progress']);
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          activeConversationProvider.overrideWith(_OpenHermesChat.new),
        ],
      );
      addTearDown(container.dispose);
      final revisions = <int?>[];
      container.listen(
        hermesActiveTodoProvider,
        (_, next) => revisions.add(next.asData?.value?.revision),
        fireImmediately: true,
      );
      await _settle();

      gateway.event('todo.updated', plan(2, ['completed']));
      await _settle();

      check(revisions.whereType<int>()).deepEquals([1, 2]);
    });

    test('a Hermes turn inside an OpenWebUI chat shows its plan', () async {
      final gateway = _Authority()..todoState = plan(3, ['in_progress']);
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          activeConversationProvider.overrideWith(_MixedChat.new),
          chatMessagesProvider.overrideWith(_MixedMessages.new),
        ],
      );
      addTearDown(container.dispose);
      final revisions = <int?>[];
      container.listen(
        hermesActiveTodoProvider,
        (_, next) => revisions.add(next.asData?.value?.revision),
        fireImmediately: true,
      );
      await _settle();
      // The reply's metadata alone, which the server could have written,
      // names no plan.
      check(revisions.whereType<int>()).isEmpty();

      // This app ran the chat's turn in that session.
      container.read(hermesActiveSessionProvider.notifier).set('local-1');
      await _settle();

      check(revisions.whereType<int>()).deepEquals([3]);
    });

    // Reopened, the chat has no runtime binding (a new chat cleared it), so
    // its plan was gone though this app ran its turn in that session.
    test('a reopened OpenWebUI chat shows the plan of its bound session',
        () async {
      final gateway = _Authority()..todoState = plan(7, ['in_progress']);
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          activeConversationProvider.overrideWith(_MixedChat.new),
          chatMessagesProvider.overrideWith(_MixedMessages.new),
          // The binding this app stored when it ran the chat's turn.
          hermesTrustedMixedSessionProvider.overrideWith((ref) => 'local-1'),
        ],
      );
      addTearDown(container.dispose);
      final revisions = <int?>[];
      container.listen(
        hermesActiveTodoProvider,
        (_, next) => revisions.add(next.asData?.value?.revision),
        fireImmediately: true,
      );
      await _settle();

      check(container.read(hermesActiveSessionProvider)).isNull();
      check(revisions.whereType<int>()).deepEquals([7]);
    });

    // A resume can move a chat to a new stored id. The chat still asks by
    // the id it had, and must not keep the plan cached from before.
    test('a chat moved to a new stored id follows its new plan', () async {
      final gateway = _Authority()..todoState = plan(5, ['in_progress']);
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      check(service.todoStateFor('local-1')!.revision).equals(5);

      gateway.incoming.addError(StateError('gone'));
      await _settle();
      gateway
        ..todoState = plan(6, ['completed', 'in_progress'])
        ..handler = (method, params) => method == 'session.resume'
            ? {...gateway.snapshot('local-1'), 'stored_session_id': 'local-2'}
            : gateway.defaults(method, params);
      await service.pendingDecisionsForSession('local-1');

      check(service.todoStateFor('local-1')!.revision).equals(6);
      check(service.todoStateFor('local-1')!.done).equals(1);
    });

    test('a cleared plan is empty, not gone', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      await service.createDesktopSession();

      gateway.event('todo.updated', plan(4, ['pending']));
      gateway.event('todo.updated', {'revision': 5, 'todos': <Object?>[]});
      await _settle();

      check(service.todoStateFor('local-1')!.isEmpty).isTrue();
    });
  });

  group('session title', () {
    test('comes from the chat\'s resume, its live infos and its '
        'auto-titling', () async {
      final gateway = _Authority()..title = 'Is the tide out?';
      final service = _service(gateway);
      final seen = <(String, String)>[];
      // Completed by the listener itself, as it takes its first, third
      // and fourth title.
      final heard = {
        1: Completer<void>(),
        3: Completer<void>(),
        4: Completer<void>(),
      };
      final sub = service.sessionTitleChanges.listen((change) {
        seen.add((change.sessionId, change.title));
        heard[seen.length]?.complete();
      });
      addTearDown(sub.cancel);

      await service.pendingDecisionsForSession('local-1');
      await heard[1]!.future;
      // A repeat, an info without a title and an untitled one change
      // nothing.
      gateway.event('session.info', {'title': 'Is the tide out?'});
      gateway.event('session.info', {'cwd': '/home/dev/sample-app'});
      gateway.event('session.info', {'title': ''});
      gateway.event('session.title', {
        'session_id': 'local-1',
        'title': 'Tide pool survey',
      });
      // Another chat's title stays with that chat.
      gateway.event(
        'session.info',
        {'title': 'Rock pools'},
        session: 'local-other',
      );
      await heard[3]!.future;

      check(seen).deepEquals([
        ('local-1', 'Is the tide out?'),
        ('local-1', 'Tide pool survey'),
        ('local-other', 'Rock pools'),
      ]);

      // A rename made here is announced too, whatever the gateway says
      // after: the titles known for the connection follow it.
      await service.renameSession('local-1', 'Harbour notes');
      await heard[4]!.future;
      check(seen.last).equals(('local-1', 'Harbour notes'));
    });

    test('names the open chat, but not a Bot Chat or an Open WebUI '
        'chat', () async {
      final gateway = _Authority();
      var listReads = 0;
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/sessions': (_) {
            listReads++;
            return (200, {'sessions': <Object?>[]});
          },
        }),
      );
      await service.pendingDecisionsForSession('local-1');
      ProviderContainer open(ActiveConversationNotifier Function() chat) {
        final container = ProviderContainer(
          overrides: [
            // As the app builds it: the service's own provider follows its
            // titles, and the session list depends on that provider.
            hermesApiServiceProvider.overrideWith((ref) {
              followHermesSessionTitles(ref, service);
              return service;
            }),
            activeConversationProvider.overrideWith(chat),
            chatMessagesProvider.overrideWith(_MixedMessages.new),
          ],
        );
        addTearDown(container.dispose);
        container.listen(hermesSessionsProvider, (_, _) {});
        return container;
      }

      final native = open(_NativeHermesChat.new);
      await native.read(hermesSessionsProvider.future);
      final listedBefore = listReads;
      final retitled = Completer<void>();
      native.listen(activeConversationProvider, (_, chat) {
        if (chat?.title == 'Tide pool survey' && !retitled.isCompleted) {
          retitled.complete();
        }
      });
      gateway.event('session.title', {
        'session_id': 'local-1',
        'title': 'Tide pool survey',
      });
      await retitled.future;
      // The session list is read again for the new title.
      await native.read(hermesSessionsProvider.future);
      check(listReads).equals(listedBefore + 1);
      // A Bot Chat and an Open WebUI chat are offered the same title, as the
      // listener offers it, and keep theirs.
      final offer = Provider<void>(
        (ref) => adoptHermesSessionTitle(ref, 'local-1', 'Tide pool survey'),
      );
      final bot = open(_BotHermesChat.new)..read(offer);
      final mixed = open(_MixedChat.new)..read(offer);

      final named = native.read(activeConversationProvider)!;
      check(named.title).equals('Tide pool survey');
      check(isNativeHermesConversation(named)).isTrue();
      // The shown reply stays: the chat takes the messages on screen.
      check(named.messages.map((m) => m.id)).deepEquals(['reply-1']);
      check(
        native.read(chatMessagesProvider).map((m) => m.id),
      ).deepEquals(['reply-1']);
      check(bot.read(activeConversationProvider)!.title).equals('Bot Chat');
      check(
        chatHermesBotPresentation(bot.read(activeConversationProvider))?.title,
      ).equals('Synthetic bot');
      check(mixed.read(activeConversationProvider)!.title).equals('Tides');
    });
  });

  group('working directory', () {
    test('comes from the chat\'s resume and its live infos', () async {
      final gateway = _Authority()..cwd = '/home/dev/sample-app';
      final service = _service(gateway);
      final seen = <String?>[];
      final sub = service.workingDirectoriesFor('local-1').listen(seen.add);
      addTearDown(sub.cancel);

      await service.pendingDecisionsForSession('local-1');
      await _settle();
      gateway.event('session.info', {'cwd': '/home/dev/other-app'});
      // A partial info, or one without a directory, changes nothing.
      gateway.event('session.info', {'service_tier': 'fast'});
      gateway.event('session.info', {'cwd': ''});
      // Another chat's directory stays with that chat.
      gateway.event(
        'session.info',
        {'cwd': '/srv/elsewhere'},
        session: 'local-other',
      );
      await _settle();

      check(
        seen,
      ).deepEquals([null, '/home/dev/sample-app', '/home/dev/other-app']);
    });

    test('a new chat has the directory it was created in', () async {
      final gateway = _Authority()..cwd = '/home/dev/sample-app';
      final service = _service(gateway);

      await service.createDesktopSession();

      check(
        await service.workingDirectoriesFor('local-1').first,
      ).equals('/home/dev/sample-app');
    });

    test('the open chat\'s directory is provided live', () async {
      final gateway = _Authority()..cwd = '/home/dev/sample-app';
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(service),
          activeConversationProvider.overrideWith(_OpenHermesChat.new),
        ],
      );
      addTearDown(container.dispose);
      final seen = <String?>[];
      container.listen(
        hermesActiveWorkingDirectoryProvider,
        (_, next) => seen.add(next.asData?.value),
        fireImmediately: true,
      );
      await _settle();

      gateway.event('session.info', {'cwd': '/home/dev/other-app'});
      await _settle();

      check(
        seen.whereType<String>(),
      ).deepEquals(['/home/dev/sample-app', '/home/dev/other-app']);
    });

    // Deleted chats kept their directories, and the oldest kept one was
    // dropped for a new one without telling the chat that showed it.
    test('is forgotten with its chat, and when it makes room', () async {
      final gateway = _Authority()..cwd = '/home/dev/sample-app';
      final rest = _Rest({
        'GET /api/sessions/local-1/mutation-snapshot': (_) => (
          200,
          {
            'session_id': 'local-1',
            'exists': true,
            'runtime_revision': 3,
            'runtime_generation': 2,
          },
        ),
        'DELETE /api/sessions/local-1': (_) => (200, {'ok': true}),
      });
      final service = _service(gateway, rest: rest);
      await service.createDesktopSession();
      final seen = <String?>[];
      final sub = service.workingDirectoriesFor('local-1').listen(seen.add);
      addTearDown(sub.cancel);
      await _settle();

      await service.deleteSession('local-1');
      await _settle();
      check(seen).deepEquals(['/home/dev/sample-app', null]);

      // Of 65 chats, the one used longest ago makes room, and is told. A
      // chat whose directory was read since (reopened) keeps it.
      void report(int chat, [String? cwd]) => gateway.event(
        'session.info',
        {'cwd': cwd ?? '/srv/chat-$chat'},
        session: 'chat-$chat',
      );
      final pushedOut = <String?>[];
      final pushedOutSub = service
          .workingDirectoriesFor('chat-1')
          .listen(pushedOut.add);
      addTearDown(pushedOutSub.cancel);
      for (var chat = 0; chat < 64; chat++) {
        report(chat);
      }
      await _settle();
      check(
        await service.workingDirectoriesFor('chat-0').first,
      ).equals('/srv/chat-0');
      report(64);
      await _settle();
      check(pushedOut).deepEquals([null, '/srv/chat-1', null]);
      check(
        await service.workingDirectoriesFor('chat-0').first,
      ).equals('/srv/chat-0');

      // Reported again, even unchanged, a directory is kept anew, and its
      // chat hears nothing new.
      final again = <String?>[];
      final againSub = service
          .workingDirectoriesFor('chat-2')
          .listen(again.add);
      addTearDown(againSub.cancel);
      report(2);
      report(3);
      report(65);
      await _settle();
      check(again).deepEquals(['/srv/chat-2']);
      check(
        await service.workingDirectoriesFor('chat-3').first,
      ).equals('/srv/chat-3');
      check(await service.workingDirectoriesFor('chat-4').first).isNull();
    });

    test('is given only to the replies of the open chat\'s session', () async {
      final gateway = _Authority()..cwd = '/home/dev/sample-app';
      final service = _service(gateway);
      await service.pendingDecisionsForSession('local-1');
      ProviderContainer open(ActiveConversationNotifier Function() chat) {
        final container = ProviderContainer(
          overrides: [
            hermesApiServiceProvider.overrideWithValue(service),
            activeConversationProvider.overrideWith(chat),
            chatMessagesProvider.overrideWith(_MixedMessages.new),
          ],
        );
        addTearDown(container.dispose);
        container
          ..listen(hermesReplyWorkingDirectoryProvider('local-1'), (_, _) {})
          ..listen(hermesReplyWorkingDirectoryProvider('local-9'), (_, _) {})
          ..listen(hermesReplyWorkingDirectoryProvider(null), (_, _) {});
        return container;
      }

      // A native Hermes chat runs every reply in its one session.
      final native = open(_NativeHermesChat.new);
      await _settle();
      for (final reply in ['local-1', 'local-9', null]) {
        check(
          because: '$reply',
          native.read(hermesReplyWorkingDirectoryProvider(reply)),
        ).equals('/home/dev/sample-app');
      }

      // An OpenWebUI chat's Hermes turns can run in different sessions.
      final mixed = open(_MixedChat.new);
      mixed.read(hermesActiveSessionProvider.notifier).set('local-1');
      await _settle();
      check(
        mixed.read(hermesReplyWorkingDirectoryProvider('local-1')),
      ).equals('/home/dev/sample-app');
      check(mixed.read(hermesReplyWorkingDirectoryProvider('local-9'))).isNull();
      check(mixed.read(hermesReplyWorkingDirectoryProvider(null))).isNull();
    });
  });

  test('a bot chat is looked up by its title', () async {
    final gateway = _Authority();
    final service = _service(gateway);

    final stored = await service.openBotChat(
      const HermesBot(name: 'default', title: 'Synthetic bot'),
    );

    check(stored).equals('local-bot');
    final resume = gateway.calls('session.resume').single;
    check(resume['title']).equals('Bot Chat');
    check(resume.containsKey('session_id')).isFalse();
  });

  test(
    'opening a bot chat fails closed on profile_mismatch without calling session.create',
    () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          throw const _Refusal(4001, 'profile_mismatch', {
            'reason': 'profile_mismatch',
          });
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      Object? failure;
      try {
        await service.openBotChat(
          const HermesBot(
            name: 'sibling',
            title: 'Sibling bot',
            chatSessionId: 'sibling-chat-1',
          ),
        );
      } catch (error) {
        failure = error;
      }
      check(failure).isA<HermesDesktopRpcException>()
        ..has((e) => e.code, 'code').equals(4001)
        ..has((e) => e.reason, 'reason').equals('profile_mismatch');
      check(gateway.calls('session.resume')).length.equals(1);
      check(gateway.calls('session.create')).isEmpty();
    },
  );

  test(
    'a legacy dashboard socket fails closed on a bot chat it cannot resume',
    () async {
      final gateway = _Authority()..readyPayload = const {};
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          throw const _Refusal(4130, 'Session too large to resume');
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      Object? failure;
      try {
        await service.openBotChat(
          const HermesBot(name: 'researcher', title: 'Research'),
        );
      } catch (error) {
        failure = error;
      }
      check(failure)
          .isA<HermesDesktopRpcException>()
          .has((error) => error.code, 'code')
          .equals(4130);
      // A legacy socket mints a second "Bot Chat" on any create, so a refusal
      // that is not "not found" must never reach the title lookup or one.
      check(gateway.calls('session.create')).isEmpty();
      final resumes = gateway.calls('session.resume');
      check(resumes).length.equals(1);
      check(resumes.single.containsKey('session_id')).isTrue();
      check(resumes.single.containsKey('title')).isFalse();
    },
  );

  test(
    'opening a bot chat falls back from a stale id and creates only on not_found',
    () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.resume') {
          throw const _Refusal(4001, 'not_found', {'reason': 'not_found'});
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      final stored = await service.openBotChat(
        const HermesBot(
          name: 'researcher',
          title: 'Research',
          chatSessionId: 'retired-bot-chat',
        ),
      );

      check(stored).equals('local-1');
      final resumes = gateway.calls('session.resume');
      check(resumes).length.equals(2);
      check(resumes[0]['session_id']).equals('retired-bot-chat');
      check(resumes[1]['title']).equals('Bot Chat');
      check(gateway.calls('session.create')).length.equals(1);
    },
  );

  test(
    'a compressed canonical bot chat correlates with its logical owner and preserves its profile on transient reopen failures',
    () async {
      final gateway = _Authority();
      var failNextResume = false;
      gateway.handler = (method, params) {
        if (method == 'profiles.list') {
          return {
            'bot_mode_protocol': true,
            'profiles': [
              {
                'name': 'researcher',
                'ui_meta': {
                  'hermes-bots': {'title': 'Research'},
                },
                'canonical_session': {
                  'id': 'local-root',
                  'resolved_id': 'tip-2',
                  'preview': 'Compressed summary',
                  'last_active': 1767226000,
                },
              },
            ],
          };
        }
        if (method == 'session.resume') {
          if (failNextResume) {
            throw const _Refusal(4001, 'runtime_draining', {
              'reason': 'runtime_draining',
              'detail': 'the profile is still starting',
            });
          }
          // Canonical resume maps either physical tip or logical root back to
          // the logical owner.
          return gateway.snapshot('local-root');
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      final listed = (await service.listBots()).single;
      check(listed.chatSessionId).equals('local-root');
      check(listed.ownsSession('local-root')).isTrue();
      check(listed.ownsSession('tip-2')).isTrue();

      // Even a tip-keyed row from HermesBot.fromJson correlates after resume
      // returns the logical owner.
      final tipKeyed = HermesBot.fromJson({
        'name': 'researcher',
        'ui_meta': {
          'hermes-bots': {'title': 'Research'},
        },
        'canonical_session': {
          'id': 'local-root',
          'resolved_id': 'tip-2',
        },
      })!;
      final stored = await service.openBotChat(tipKeyed);
      check(stored).equals('local-root');
      check(tipKeyed.ownsSession(stored)).isTrue();

      // A transient reopen failure on an already-bound Bot Chat must keep its
      // profile mapping so later session calls stay scoped to the bot profile.
      failNextResume = true;
      await check(
        service.openBotChat(listed),
      ).throws<HermesDesktopRpcException>();

      await service.interrupt('local-root');
      final interrupt = gateway.calls('session.interrupt').single;
      check(interrupt['profile']).equals('researcher');
    },
  );

  test('an undo refused because the chat moved on is not sent again',
      () async {
    final gateway = _Authority();
    gateway.handler = (method, params) {
      if (method == 'session.mutate' && params['operation'] == 'rewind') {
        // Another turn landed after the undo chose its row.
        throw const _Refusal(4001, 'stale_generation', {
          'reason': 'stale_generation',
          'revision': 3,
          'execution_generation': 3,
        });
      }
      return gateway.defaults(method, params);
    };
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/sessions/local-1/messages': (_) => (
          200,
          {
            'messages': [
              {'id': 7, 'role': 'user', 'content': 'Plan the trip'},
              {'id': 8, 'role': 'assistant', 'content': 'Done.'},
            ],
          },
        ),
      }),
    );
    await service.createDesktopSession();

    await check(
      service.undoLastTurn('local-1', rowId: 7),
    ).throws<StateError>();
    check(
      gateway.calls('session.mutate').where((p) => p['operation'] == 'rewind'),
    ).length.equals(1);
  });

  _undoCases();

  test('a bot chat too long to read whole refuses history changes',
      () async {
    final gateway = _Authority();
    gateway.handler = (method, params) => method == 'session.history'
        ? {
            'messages': [
              for (var n = 0; n <= 10000; n++)
                {'id': n + 1, 'role': 'user', 'content': 'Turn $n'},
            ],
          }
        : gateway.defaults(method, params);
    final service = _service(gateway);
    final stored = await service.openBotChat(
      const HermesBot(name: 'default', title: 'Synthetic bot'),
    );

    await check(service.getCurrentSessionMessages(stored)).throws<StateError>();
    // Shown, it keeps its bound.
    check(await service.getSessionMessages(stored)).length.equals(10000);
  });

  group('a gateway that is starting', () {
    test('is tried again until it is ready', () async {
      var probes = 0;
      final gateway = _Authority();
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/status': (_) => probes++ == 0
              ? (503, {'error': 'gateway_not_ready', 'state': 'starting'})
              : (200, {'auth_required': false}),
        }),
      );

      check(await service.createDesktopSession()).equals('local-1');
      check(probes).isGreaterOrEqual(2);
    });

    test('is reported as starting, not as a sign-in failure', () async {
      final gateway = _Authority();
      final service = _service(
        gateway,
        retryDelays: const [Duration.zero, Duration.zero],
        rest: _Rest({
          'GET /api/status': (_) =>
              (503, {'error': 'gateway_not_ready', 'state': 'draining'}),
        }),
      );

      await check(service.createDesktopSession())
          .throws<HermesDesktopGatewayStartingException>();
    });
  });

  test('the status screen reads the signed-in status', () async {
    final gateway = _Authority();
    final service = _service(
      gateway,
      rest: _Rest({
        'GET /api/status': (options) =>
            options.headers['Authorization'] == 'Bearer session-token'
            ? (
                200,
                {
                  'auth_required': true,
                  'version': '0.23.0',
                  'active_sessions': 2,
                },
              )
            : (
                200,
                {
                  'auth_required': true,
                  'version': '0.23.0',
                  'auth_providers': ['session-token'],
                },
              ),
      }),
    );

    final status = await service.healthDetailed();

    check(status['active_sessions']).equals(2);
  });

  test('skills are rescanned for an open chat', () async {
    final gateway = _Authority();
    final service = _service(gateway);

    await service.reloadSkills();
    check(gateway.calls('skills.reload')).isEmpty();

    await service.createDesktopSession();
    await service.reloadSkills();
    check(gateway.calls('skills.reload').single)
        .deepEquals({'profile': 'default', 'session_id': 'local-1'});
  });

  test('installed skills are listed from their categories', () async {
    final gateway = _Authority();
    gateway.handler = (method, params) => switch (method) {
      'skills.manage' => {
        'skills': {
          'notes': ['apple-notes', 'obsidian'],
          'media': ['youtube-content'],
        },
      },
      'commands.catalog' => {
        'pairs': [
          ['/obsidian', 'Work with an Obsidian vault'],
        ],
      },
      _ => gateway.defaults(method, params),
    };
    final service = _service(gateway);

    final skills = await service.listSkills();

    check(skills.map((skill) => skill['name']))
        .deepEquals(['apple-notes', 'obsidian', 'youtube-content']);
    check(skills[1]['description']).equals('Work with an Obsidian vault');
  });

  group('queue', () {
    test('lists the queued turns in the order the gateway runs them', () async {
      final gateway = _Authority()
        ..pending = [
          _pendingRow('adm-run', 1, status: 'started', text: 'Plan a trip'),
          _pendingRow('adm-3', 3, text: 'And the parking', controls: []),
          _pendingRow('adm-2', 2, text: 'Then list the ferry times'),
          _pendingRow('adm-st', 4, status: 'started', steering: true),
        ];
      final service = _service(gateway);

      final turns = await service.readQueue('local-1');

      check(turns).isNotNull().deepEquals(const [
        HermesQueuedTurn(
          id: 'adm-2',
          text: 'Then list the ferry times',
          submissionId: 'sub-adm-2',
          editable: true,
        ),
        HermesQueuedTurn(
          id: 'adm-3',
          text: 'And the parking',
          submissionId: 'sub-adm-3',
        ),
      ]);
      check(service.queuedTurnsFor('local-1')).equals(turns);
    });

    test('follows the queue the gateway sends with each change, never an '
        'older one', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      check(await service.readQueue('local-1')).isNotNull().isEmpty();
      final changes = <String>[];
      final changed = StreamIterator(
        service.queueChanges.map((id) {
          changes.add(id);
          return id;
        }),
      );

      gateway.event('session.info', {
        'running': true,
        'pending': [_pendingRow('adm-5', 5, text: 'Newer')],
      }, seq: 5);
      check(await changed.moveNext()).isTrue();
      check(service.queuedTurnsFor('local-1')!.single.id).equals('adm-5');

      // Sent before the one above: it changes nothing.
      gateway.event('session.info', {
        'running': true,
        'pending': [_pendingRow('adm-3', 3, text: 'Older')],
      }, seq: 3);
      gateway.event('session.info', {
        'running': true,
        'pending': <Object?>[],
      }, seq: 6);
      check(await changed.moveNext()).isTrue();

      check(service.queuedTurnsFor('local-1')).isNotNull().isEmpty();
      check(changes).deepEquals(['local-1', 'local-1']);
      await changed.cancel();
    });

    _sentTurnCases();

    test('is not listed by a gateway without a session authority', () async {
      final gateway = _Authority()..readyPayload = const {};
      final service = _service(gateway);

      check(await service.readQueue('local-1')).isNull();
      check(service.queuedTurnsFor('local-1')).isNull();
    });

    test('is read again after the socket drops', () async {
      final gateway = _Authority()
        ..pending = [_pendingRow('adm-2', 2, text: 'Queued')];
      final service = _service(gateway);
      await service.readQueue('local-1');
      final changed = service.queueChanges.first;

      gateway.incoming.addError(StateError('dropped'));

      check(await changed).equals('local-1');
      check(service.queueIsListed('local-1')).isFalse();
      check(await service.readQueue('local-1')).isNotNull().length.equals(1);
      check(service.queueIsListed('local-1')).isTrue();
    });

    test('an edit replaces the turn under its own submission id', () async {
      final gateway = _Authority()
        ..pending = [_pendingRow('adm-2', 2, text: 'Ferry times')];
      final service = _service(gateway);

      final result = await service.editQueuedTurn(
        'local-1',
        'adm-2',
        'Evening ferry times',
      );

      check(result.outcome).equals(HermesQueueOutcome.done);
      check(gateway.calls('prompt.replace_queued').single).deepEquals({
        'profile': 'default',
        'session_id': 'local-1',
        'admission_id': 'adm-2',
        'submission_id': result.submissionId,
        'text': 'Evening ferry times',
      });
    });

    for (final (receipt, outcome) in [
      ({'status': 'started'}, HermesQueueOutcome.started),
      ({'status': 'terminal', 'outcome': 'cancelled'}, HermesQueueOutcome.gone),
    ]) {
      test('an edit of a turn that is no longer queued says why '
          '(${receipt.values.join(' ')})', () async {
        final gateway = _Authority();
        gateway.handler = (method, params) => switch (method) {
          'prompt.replace_queued' => throw const _Refusal(
            4009,
            'admission_started',
            {'reason': 'admission_started'},
          ),
          'prompt.receipt' => {'admission_id': 'adm-2', ...receipt},
          _ => gateway.defaults(method, params),
        };
        final service = _service(gateway);

        final result = await service.editQueuedTurn(
          'local-1',
          'adm-2',
          'Evening ferry times',
        );

        check(result.outcome).equals(outcome);
        check(gateway.calls('prompt.replace_queued')).length.equals(1);
      });
    }

    test(
      'an edit whose answer was lost is sent once more under the same id',
      () async {
        final gateway = _Authority();
        var replaces = 0;
        gateway.handler = (method, params) {
          if (method == 'prompt.replace_queued' && replaces++ == 0) {
            scheduleMicrotask(
              () => gateway.incoming.addError(StateError('dropped')),
            );
            return _Authority.silent;
          }
          return gateway.defaults(method, params);
        };
        final service = _service(gateway);

        final result = await service.editQueuedTurn(
          'local-1',
          'adm-2',
          'Evening ferry times',
        );

        check(result.outcome).equals(HermesQueueOutcome.done);
        final sent = gateway.calls('prompt.replace_queued');
        check(sent).length.equals(2);
        check(sent.last['submission_id']).equals(sent.first['submission_id']);
      },
    );

    test(
      'an edit lost twice is not known, and is tried again under its id',
      () async {
        final gateway = _Authority();
        var drop = true;
        gateway.handler = (method, params) {
          if (method == 'prompt.replace_queued' && drop) {
            scheduleMicrotask(
              () => gateway.incoming.addError(StateError('dropped')),
            );
            return _Authority.silent;
          }
          return gateway.defaults(method, params);
        };
        final service = _service(gateway);

        final lost = await service.editQueuedTurn(
          'local-1',
          'adm-2',
          'Evening ferry times',
        );
        check(lost.outcome).equals(HermesQueueOutcome.unknown);

        drop = false;
        final again = await service.editQueuedTurn(
          'local-1',
          'adm-2',
          'Evening ferry times',
          submissionId: lost.submissionId,
        );

        check(again.outcome).equals(HermesQueueOutcome.done);
        check(
          gateway.calls('prompt.replace_queued').map((c) => c['submission_id']),
        ).every((id) => id.equals(lost.submissionId));
      },
    );

    for (final (receipt, outcome) in [
      ({'status': 'terminal', 'outcome': 'cancelled'}, HermesQueueOutcome.done),
      (
        {'status': 'terminal', 'outcome': 'interrupted'},
        HermesQueueOutcome.started,
      ),
      ({'status': 'started'}, HermesQueueOutcome.started),
      // Neither stopped nor taken out: Hermes lost track of the turn.
      ({'status': 'unknown'}, HermesQueueOutcome.unknown),
      ({'status': 'terminal', 'outcome': 'completed'}, HermesQueueOutcome.gone),
    ]) {
      test('a removal reports what the gateway did '
          '(${receipt.values.join(' ')})', () async {
        final gateway = _Authority();
        gateway.handler = (method, params) => method == 'prompt.cancel'
            ? {'admission_id': 'adm-2', ...receipt}
            : gateway.defaults(method, params);
        final service = _service(gateway);

        check(await service.removeQueuedTurn('local-1', 'adm-2'))
            .equals(outcome);
        check(gateway.calls('prompt.cancel').single).deepEquals({
          'profile': 'default',
          'session_id': 'local-1',
          'admission_id': 'adm-2',
        });
      });
    }

    test('a removal of a turn the gateway no longer has is gone', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) => method == 'prompt.cancel'
          ? throw const _Refusal(4004, 'not_found', {'reason': 'not_found'})
          : gateway.defaults(method, params);
      final service = _service(gateway);

      check(await service.removeQueuedTurn('local-1', 'adm-2'))
          .equals(HermesQueueOutcome.gone);
    });

    test('a removal whose answer was lost is sent once more', () async {
      final gateway = _Authority();
      var cancels = 0;
      gateway.handler = (method, params) {
        if (method == 'prompt.cancel' && cancels++ == 0) {
          scheduleMicrotask(
            () => gateway.incoming.addError(StateError('dropped')),
          );
          return _Authority.silent;
        }
        if (method == 'prompt.cancel') {
          return {'status': 'terminal', 'outcome': 'cancelled'};
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);

      check(await service.removeQueuedTurn('local-1', 'adm-2'))
          .equals(HermesQueueOutcome.done);
      check(gateway.calls('prompt.cancel')).length.equals(2);
    });
  });

  group('tail-first transcript paging', () {
    test('pages ordinary sessions with order=latest and supports older pages', () async {
      final queries = <Map<String, String>>[];
      final gateway = _Authority();
      final totalRows = [
        for (var i = 1; i <= 120; i++)
          {'id': i, 'role': i.isOdd ? 'user' : 'assistant', 'content': 'row-$i'},
      ];
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/sessions/local-1/messages': (request) {
            queries.add(Map<String, String>.from(request.uri.queryParameters));
            final limit = int.parse(request.uri.queryParameters['limit'] ?? '50');
            final offset = int.parse(request.uri.queryParameters['offset'] ?? '0');
            final order = request.uri.queryParameters['order'];
            final end = (totalRows.length - offset).clamp(0, totalRows.length);
            final start = (end - limit).clamp(0, end);
            final slice = totalRows.sublist(start, end);
            return (
              200,
              {
                'session_id': 'local-1',
                'messages': slice,
                'pagination': {
                  'limit': limit,
                  'offset': offset,
                  'order': order,
                  'returned': slice.length,
                },
              },
            );
          },
        }),
      );

      final first = await service.getSessionMessagesPage('local-1');
      check(first.honoredLatest).isTrue();
      check(first.hasOlder).isTrue();
      check(first.nextOffset).equals(50);
      check(first.messages.first['id']).equals(71);
      check(first.messages.last['id']).equals(120);
      check(queries.single['order']).equals('latest');
      check(queries.single['limit']).equals('50');
      check(queries.single['offset']).equals('0');

      final second = await service.getSessionMessagesPage(
        'local-1',
        offset: first.nextOffset!,
      );
      check(second.hasOlder).isTrue();
      check(second.nextOffset).equals(100);
      check(second.messages.first['id']).equals(21);
      check(second.messages.last['id']).equals(70);

      final third = await service.getSessionMessagesPage(
        'local-1',
        offset: second.nextOffset!,
      );
      check(third.hasOlder).isFalse();
      check(third.nextOffset).isNull();
      check(third.messages.first['id']).equals(1);
      check(third.messages.last['id']).equals(20);
    });

    // A page with no question reads back a slice, then a page, for one.
    // The session can change between the page's read and the reads behind
    // it: a reply goes on (two rows more) or an undo takes rows off. The
    // page holds each row once and still starts at the question.
    for (final (change, alter, newestLast, nextOffset, reads)
        in <
          (
            String,
            void Function(List<Map<String, Object?>>),
            int,
            int,
            List<String>,
          )
        >[
          ('nothing', (_) {}, 70, 60, ['0:50', '49:10', '58:50']),
          (
            'a reply going on',
            (rows) => rows.addAll([
              {'id': 71, 'role': 'tool', 'content': 'row-71'},
              {'id': 72, 'role': 'assistant', 'content': 'row-72'},
            ]),
            70,
            62,
            ['0:50', '49:10', '58:50'],
          ),
          // The undo lands after the page was read: the page keeps what it
          // read, and the reads behind it find its first row where the undo
          // moved it, so the next page starts where the chat now is.
          (
            'an undo',
            (rows) => rows.removeRange(68, 70),
            70,
            58,
            ['0:50', '49:10', '40:10', '49:50'],
          ),
        ]) {
      test('reads its newest rows from a question on, never a turn cut off '
          'mid tool call, when $change comes between the reads', () async {
        final queries = <Map<String, String>>[];
        final gateway = _Authority();
        // Five short turns, then one long one: a question and 59 rows of
        // tool calls, results and answers, more than a page holds.
        final totalRows = <Map<String, Object?>>[
          for (var i = 1; i <= 10; i++)
            {
              'id': i,
              'role': i.isOdd ? 'user' : 'assistant',
              'content': 'row-$i',
            },
          {'id': 11, 'role': 'user', 'content': 'row-11'},
          for (var i = 12; i <= 70; i++)
            {
              'id': i,
              'role': i.isEven ? 'assistant' : 'tool',
              'content': 'row-$i',
            },
        ];
        final service = _service(
          gateway,
          rest: _newestFirst(
            totalRows,
            queries,
            afterFirst: () => alter(totalRows),
          ),
        );

        final newest = await service.getSessionMessagesPage('local-1');
        check(newest.messages.map((row) => row['id']))
            .deepEquals([for (var i = 11; i <= newestLast; i++) i]);
        check(newest.hasOlder).isTrue();
        check(newest.nextOffset).equals(nextOffset);
        check(queries.map((query) => '${query['offset']}:${query['limit']}'))
            .deepEquals(reads);

        final rest = await service.getSessionMessagesPage(
          'local-1',
          offset: newest.nextOffset!,
        );
        check(rest.messages.map((row) => row['id']))
            .deepEquals([for (var i = 1; i <= 10; i++) i]);
        check(rest.hasOlder).isFalse();
      });
    }

    // Most newest pages open partway into a turn but hold a question: the
    // open is one read, shown from the page's first question on, and the
    // rows before it come with the older page, which follows on from there
    // with no row repeated or missed.
    test('opens on one read when its newest page holds a question, and the '
        'older page follows on from where it starts', () async {
      final queries = <Map<String, String>>[];
      // Turns of a question, a tool row and an answer.
      final totalRows = <Map<String, Object?>>[
        for (var i = 1; i <= 70; i++)
          {
            'id': i,
            'role': switch (i % 3) {
              1 => 'user',
              2 => 'tool',
              _ => 'assistant',
            },
            'content': 'row-$i',
          },
      ];
      final service = _service(
        _Authority(),
        rest: _newestFirst(totalRows, queries),
      );

      final newest = await service.getSessionMessagesPage('local-1');
      check(queries.map((query) => query['offset'])).deepEquals(['0']);
      check(newest.messages.first['id']).equals(22);
      check(newest.messages.last['id']).equals(70);
      check(newest.hasOlder).isTrue();
      check(newest.nextOffset).equals(49);

      final older = await service.getSessionMessagesPage(
        'local-1',
        offset: newest.nextOffset!,
      );
      check([...older.messages, ...newest.messages].map((row) => row['id']))
          .deepEquals([for (var i = 1; i <= 70; i++) i]);
      check(older.hasOlder).isFalse();
    });

    // An older page is read from the place last known for the oldest row
    // the window holds (row 71 of 120 here, its offset 50), overlapping the
    // window by that row: on a chat that did not move it is one request,
    // and when rows were taken off or added since (by another client, say)
    // the page still starts right behind row 71. When row 71 itself is gone
    // the read fails rather than join a page it cannot place.
    for (final (change, alter, ids, nextOffset, offsets)
        in <
          (
            String,
            void Function(List<Map<String, Object?>>),
            List<int>?,
            int?,
            List<String>,
          )
        >[
          (
            'nothing moved',
            (_) {},
            [for (var i = 23; i <= 70; i++) i],
            98,
            ['49'],
          ),
          (
            'rows taken off after the window',
            (rows) => rows.removeRange(110, 120),
            [for (var i = 61; i <= 70; i++) i],
            50,
            ['49', '0'],
          ),
          (
            'rows added after the window',
            (rows) => rows.addAll([
              for (var i = 121; i <= 130; i++)
                {
                  'id': i,
                  'role': i.isOdd ? 'user' : 'assistant',
                  'content': 'row-$i',
                },
            ]),
            [for (var i = 33; i <= 70; i++) i],
            98,
            ['49'],
          ),
          (
            "the window's oldest row taken off",
            (rows) => rows.removeRange(60, 80),
            null,
            null,
            ['49', '0'],
          ),
        ]) {
      test('an older page meets the rows held when $change', () async {
        final queries = <Map<String, String>>[];
        final totalRows = <Map<String, Object?>>[
          for (var i = 1; i <= 120; i++)
            {
              'id': i,
              'role': i.isOdd ? 'user' : 'assistant',
              'content': 'row-$i',
            },
        ];
        alter(totalRows);
        final service = _service(
          _Authority(),
          rest: _newestFirst(totalRows, queries),
        );

        final read = service.getSessionMessagesPage(
          'local-1',
          offset: 50,
          before: 71,
        );

        if (ids == null) {
          await check(read).throws<StateError>();
        } else {
          final page = await read;
          check(page.messages.map((row) => row['id'])).deepEquals(ids);
          check(page.nextOffset).equals(nextOffset);
        }
        check(queries.take(offsets.length).map((query) => query['offset']))
            .deepEquals(offsets);
      });
    }

    // A turn far longer than a page: the open reads back a slice and one
    // page for its question, then shows the rows it read, with where the
    // next older page starts; the question is left to Show earlier.
    test('an open reads back a slice and one page at most for its '
        'question', () async {
      final queries = <Map<String, String>>[];
      final totalRows = <Map<String, Object?>>[
        {'id': 1, 'role': 'user', 'content': 'row-1'},
        for (var i = 2; i <= 201; i++)
          {'id': i, 'role': 'assistant', 'content': 'row-$i'},
      ];
      final service = _service(
        _Authority(),
        rest: _newestFirst(totalRows, queries),
      );

      final page = await service.getSessionMessagesPage('local-1');

      check(queries.map((query) => '${query['offset']}:${query['limit']}'))
          .deepEquals(['0:50', '49:10', '58:50']);
      check(page.messages.first['id']).equals(94);
      check(page.messages.last['id']).equals(201);
      check(page.hasOlder).isTrue();
      check(page.nextOffset).equals(108);
    });

    // A gateway that pages one row at a time: reading back for a question
    // from a page that holds none takes nothing new on each read, and stops
    // rather than read the same row without end.
    test('a page with no question stops reading back when a read takes '
        'nothing', () async {
      var reads = 0;
      final totalRows = <Map<String, Object?>>[
        for (var i = 1; i <= 5; i++)
          {'id': i, 'role': 'assistant', 'content': 'row-$i'},
      ];
      final service = _service(
        _Authority(),
        rest: _Rest({
          'GET /api/sessions/local-1/messages': (request) {
            if (++reads > 50) return (500, {'detail': 'read too long'});
            final offset = int.parse(request.uri.queryParameters['offset']!);
            final end = (totalRows.length - offset).clamp(0, totalRows.length);
            final slice = totalRows.sublist((end - 1).clamp(0, end), end);
            return (
              200,
              {
                'session_id': 'local-1',
                'messages': slice,
                'pagination': {
                  'limit': 1,
                  'offset': offset,
                  'order': 'latest',
                  'returned': slice.length,
                },
              },
            );
          },
        }),
      );

      final page = await service.getSessionMessagesPage('local-1');

      check(page.messages.map((row) => row['id'])).deepEquals([5]);
      // The open tries the read back three times, then shows what it read.
      check(reads).isLessOrEqual(6);
    });

    // A chat whose loaded window ends at the last row of a long turn T gets
    // a new turn: the refresh's page holds T's last rows, then the new
    // question, or reads back to that question when the new turn is longer
    // than a page. Shown alone, the page would start at the new question;
    // merged onto the window, it still meets it, and T stays.
    for (final (newTurn, rowsAfter) in [
      ('fits a page', 25),
      ('does not', 60),
    ]) {
      test('a refreshed page that starts at a new question still meets the '
          'loaded window, which keeps its rows, when the new turn '
          '$newTurn', () async {
        final queries = <Map<String, String>>[];
        final totalRows = <Map<String, Object?>>[
          for (var i = 1; i <= 70; i++)
            {
              'id': i,
              'role': i.isOdd ? 'user' : 'assistant',
              'content': 'row-$i',
            },
          // Turn T: a question and 29 rows.
          {'id': 71, 'role': 'user', 'content': 'row-71'},
          for (var i = 72; i <= 100; i++)
            {'id': i, 'role': 'assistant', 'content': 'row-$i'},
        ];
        final service = _service(
          _Authority(),
          rest: _newestFirst(totalRows, queries),
        );
        // Two pages loaded, from row 21 to T's last row.
        final window = totalRows.sublist(20);
        final last = 101 + rowsAfter;
        totalRows.addAll([
          {'id': 101, 'role': 'user', 'content': 'row-101'},
          for (var i = 102; i <= last; i++)
            {'id': i, 'role': 'assistant', 'content': 'row-$i'},
        ]);

        final fresh = await service.getSessionMessagesPage('local-1');
        final merged = mergeHermesTranscriptTailPage(
          existingRaw: window,
          freshPage: fresh,
          existingHasOlder: true,
          existingNextOffset: window.length,
          existingNextCursor: null,
        );

        check(fresh.messages.first['id']).equals(101);
        check(merged.gap).isFalse();
        check(merged.raw.map((row) => row['id']))
            .deepEquals([for (var i = 21; i <= last; i++) i]);
        check(merged.nextOffset).equals(last - 20);
      });
    }

    // The loaded window starts among the rows the refresh read back for its
    // newest question, when the next turn is longer than a page: those rows
    // stay, though the page shown alone would leave them out.
    for (final (window, rowsBefore, hasOlder) in [
      ('a short chat', 2, false),
      ('a newest page', 22, true),
    ]) {
      test('$window keeps its rows when its next turn is longer than a '
          'page', () async {
        final queries = <Map<String, String>>[];
        final totalRows = <Map<String, Object?>>[
          for (var i = 1; i <= rowsBefore; i++)
            {
              'id': i,
              'role': i.isOdd ? 'user' : 'assistant',
              'content': 'row-$i',
            },
        ];
        final service = _service(
          _Authority(),
          rest: _newestFirst(totalRows, queries),
        );
        final held = totalRows.sublist(rowsBefore - 2);
        final question = rowsBefore + 1;
        final last = question + 54;
        totalRows.addAll([
          {'id': question, 'role': 'user', 'content': 'row-$question'},
          for (var i = question + 1; i <= last; i++)
            {'id': i, 'role': 'assistant', 'content': 'row-$i'},
        ]);

        final fresh = await service.getSessionMessagesPage('local-1');
        final merged = mergeHermesTranscriptTailPage(
          existingRaw: held,
          freshPage: fresh,
          existingHasOlder: hasOlder,
          existingNextOffset: hasOlder ? held.length : null,
          existingNextCursor: null,
        );

        check(fresh.messages.first['id']).equals(question);
        check(merged.raw.map((row) => row['id']))
            .deepEquals([for (var i = rowsBefore - 1; i <= last; i++) i]);
        check(merged.hasOlder).equals(hasOlder);
        check(merged.nextOffset).equals(hasOlder ? merged.raw.length : null);
      });
    }

    test('falls back to full chronological read when legacy server omits pagination.order', () async {
      final queries = <Map<String, String>>[];
      final gateway = _Authority();
      final totalRows = [
        for (var i = 1; i <= 75; i++)
          {'id': i, 'role': i.isOdd ? 'user' : 'assistant', 'content': 'row-$i'},
      ];
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/sessions/local-1/messages': (request) {
            queries.add(Map<String, String>.from(request.uri.queryParameters));
            final limit = int.parse(request.uri.queryParameters['limit'] ?? '50');
            final offset = int.parse(request.uri.queryParameters['offset'] ?? '0');
            final end = (offset + limit).clamp(0, totalRows.length);
            final slice = offset >= totalRows.length
                ? const <Map<String, Object?>>[]
                : totalRows.sublist(offset, end);
            return (
              200,
              {
                'session_id': 'local-1',
                'messages': slice,
                // Legacy server omits 'order' and pages oldest-first.
                'pagination': {
                  'limit': limit,
                  'offset': offset,
                  'returned': slice.length,
                },
              },
            );
          },
        }),
      );

      final page = await service.getSessionMessagesPage('local-1');
      check(page.honoredLatest).isFalse();
      check(page.hasOlder).isFalse();
      check(page.nextOffset).isNull();
      check(page.messages.length).equals(75);
      check(page.messages.first['id']).equals(1);
      check(page.messages.last['id']).equals(75);
      // First request tried latest(limit=50), second continued chronologically at offset=50.
      check(queries.length).equals(2);
      check(queries[1]['order']).equals('oldest');
      check(queries[1]['offset']).equals('50');
    });

    // A legacy server that caps a page below what was asked says so in its
    // own `pagination.limit`: a page full at that cap is not the end.
    test('reads the whole chat from a legacy server that caps a page', () async {
      final queries = <Map<String, String>>[];
      final gateway = _Authority();
      final totalRows = [
        for (var i = 1; i <= 70; i++)
          {'id': i, 'role': i.isOdd ? 'user' : 'assistant', 'content': 'row-$i'},
      ];
      const cap = 25;
      final service = _service(
        gateway,
        rest: _Rest({
          'GET /api/sessions/local-1/messages': (request) {
            queries.add(Map<String, String>.from(request.uri.queryParameters));
            final asked = int.parse(request.uri.queryParameters['limit'] ?? '50');
            final limit = asked < cap ? asked : cap;
            final offset = int.parse(request.uri.queryParameters['offset'] ?? '0');
            final end = (offset + limit).clamp(0, totalRows.length);
            final slice = offset >= totalRows.length
                ? const <Map<String, Object?>>[]
                : totalRows.sublist(offset, end);
            return (
              200,
              {
                'session_id': 'local-1',
                'messages': slice,
                'pagination': {
                  'limit': limit,
                  'offset': offset,
                  'returned': slice.length,
                },
              },
            );
          },
        }),
      );

      final page = await service.getSessionMessagesPage('local-1');
      check(page.hasOlder).isFalse();
      check(page.messages.length).equals(70);
      check(page.messages.first['id']).equals(1);
      check(page.messages.last['id']).equals(70);
      check(queries.first['offset']).equals('0');
      // Every page asked for the cap the server answered with.
      check(queries.skip(1).every((q) => q['limit'] == '$cap')).isTrue();
    });

    // A Bot Chat turn longer than a page: its newest page holds no question,
    // so it reads back for one, a slice first. The cursor moves past whole
    // reads, so the slice is kept whole.
    test('a canonical Bot Chat page with no question reads back to one, a '
        'slice first', () async {
      final gateway = _Authority();
      Map<String, Object?> row(int id, String role) => {
        'row_kind': 'message',
        'row_id': id,
        'role': role,
        'text': 'Bot row $id',
      };
      gateway.handler = (method, params) {
        if (method == 'session.transcript' && params['order'] == 'latest') {
          final (rows, next) = switch (params['cursor']) {
            null => ([row(21, 'assistant'), row(22, 'assistant')], 'cur-1'),
            'cur-1' => (
              [row(18, 'assistant'), row(19, 'user'), row(20, 'assistant')],
              'cur-2',
            ),
            _ => (<Map<String, Object?>>[], null),
          };
          return {
            'session_id': params['session_id'],
            'rows': rows,
            'next_cursor': next,
            'reset': false,
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final tail = await service.getSessionMessagesPage(stored);

      check(tail.messages.map((r) => r['row_id']))
          .deepEquals([18, 19, 20, 21, 22]);
      check(tail.hasOlder).isTrue();
      check(tail.nextCursor).equals('cur-2');
      check(gateway.calls('session.transcript').map((p) => p['limit']))
          .deepEquals([kHermesDesktopTranscriptTailPageSize, 10]);
    });

    // A Bot Chat page with no question reads back for one as any chat does:
    // a slice, then one page. A question further back is left to Show
    // earlier, which goes on from where those reads got to.
    test('a Bot Chat page reading back for its question stops after a slice '
        'and one page, and keeps what it read', () async {
      final gateway = _Authority();
      var reads = 0;
      gateway.handler = (method, params) {
        if (method == 'session.transcript' && params['order'] == 'latest') {
          if (++reads > 100) throw const _Refusal(-32000, 'read too long');
          return {
            'session_id': params['session_id'],
            'rows': [
              {
                'row_kind': 'message',
                'row_id': 22 - reads,
                'role': 'assistant',
                'text': 'Bot row ${22 - reads}',
              },
            ],
            'next_cursor': 'cur-$reads',
            'reset': false,
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final tail = await service.getSessionMessagesPage(stored);

      check(tail.messages.map((r) => r['row_id'])).deepEquals([19, 20, 21]);
      check(tail.hasOlder).isTrue();
      check(tail.nextCursor).equals('cur-3');
      check(gateway.calls('session.transcript').map((p) => p['limit']))
          .deepEquals([kHermesDesktopTranscriptTailPageSize, 10, 50]);
    });

    // A Bot Chat page with no question reads back for one; when a read is
    // too large for the socket, the open shows the rows already read, with
    // the cursor they reached.
    test('a Bot Chat open keeps what it read when a read back for a question '
        'is too large', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.transcript' && params['order'] == 'latest') {
          final (id, next) = switch (params['cursor']) {
            null => (21, 'cur-1'),
            'cur-1' => (20, 'cur-2'),
            _ => (19, 'cur-3'),
          };
          return {
            'session_id': params['session_id'],
            'rows': [
              {
                'row_kind': 'message',
                'row_id': id,
                'role': 'assistant',
                // Past the socket's frame limit.
                'text': id == 19
                    ? 'x' * (kMaxHermesDesktopFrameCharacters + 1)
                    : 'Bot row $id',
              },
            ],
            'next_cursor': next,
            'reset': false,
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final tail = await service.getSessionMessagesPage(stored);

      check(tail.messages.map((r) => r['row_id'])).deepEquals([20, 21]);
      check(tail.nextCursor).equals('cur-2');
    });

    // A gateway that keeps handing out new cursors for empty pages: a read
    // of the whole history stops after so many requests, rather than read
    // without end.
    test('a whole Bot Chat read that never reaches its end stops', () async {
      final gateway = _Authority();
      var reads = 0;
      gateway.handler = (method, params) {
        if (method == 'session.transcript' && params['order'] == 'oldest') {
          if (++reads > 1200) throw const _Refusal(-32000, 'read too long');
          return {
            'session_id': params['session_id'],
            'rows': params['cursor'] == null
                ? [
                    {
                      'row_kind': 'message',
                      'row_id': 1,
                      'role': 'user',
                      'text': 'Bot row 1',
                    },
                  ]
                : const <Object?>[],
            'next_cursor': 'cur-$reads',
            'reset': false,
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      await check(service.getCurrentSessionMessages(stored))
          .throws<StateError>();
      check(reads).isLessOrEqual(1000);
    });

    test('canonical Bot Chat pages via session.transcript and falls back to session.history on legacy', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.transcript') {
          if (params['order'] == 'latest') {
            if (params['cursor'] == null) {
              return {
                'session_id': params['session_id'],
                'rows': [
                  {'row_kind': 'message', 'row_id': 11, 'role': 'user', 'text': 'Latest Q'},
                  {'row_kind': 'message', 'row_id': 12, 'role': 'assistant', 'text': 'Latest A'},
                ],
                'next_cursor': 'cur-1',
                'reset': false,
              };
            }
            return {
              'session_id': params['session_id'],
              'rows': [
                {'row_kind': 'message', 'row_id': 1, 'role': 'user', 'text': 'Earlier Q'},
                {'row_kind': 'message', 'row_id': 2, 'role': 'assistant', 'text': 'Earlier A'},
              ],
              'next_cursor': null,
              'reset': false,
            };
          }
          // order == 'oldest' for getCurrentSessionMessages
          if (params['cursor'] == null) {
            return {
              'session_id': params['session_id'],
              'rows': [
                {'row_kind': 'message', 'row_id': 1, 'role': 'user', 'text': 'Earlier Q'},
                {'row_kind': 'message', 'row_id': 2, 'role': 'assistant', 'text': 'Earlier A'},
                {'row_kind': 'message', 'row_id': 11, 'role': 'user', 'text': 'Latest Q'},
                {'row_kind': 'message', 'row_id': 12, 'role': 'assistant', 'text': 'Latest A'},
              ],
              'next_cursor': 'oldest-end',
              'reset': false,
            };
          }
          return {
            'session_id': params['session_id'],
            'rows': const <Object?>[],
            'next_cursor': 'oldest-end',
            'reset': false,
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final tail = await service.getSessionMessagesPage(stored);
      check(tail.honoredLatest).isTrue();
      check(tail.hasOlder).isTrue();
      check(tail.nextCursor).equals('cur-1');
      check(tail.byCursor).isTrue();
      check(tail.messages.map((r) => r['row_id'])).deepEquals([11, 12]);
      // A page that holds a question is one read.
      check(gateway.calls('session.transcript')).length.equals(1);
      check(gateway.calls('session.history')).isEmpty();

      final older = await service.getSessionMessagesPage(
        stored,
        cursor: tail.nextCursor,
      );
      check(older.hasOlder).isFalse();
      check(older.nextCursor).isNull();
      check(older.messages.map((r) => r['row_id'])).deepEquals([1, 2]);

      final full = await service.getCurrentSessionMessages(stored);
      check(full.map((r) => r['row_id'])).deepEquals([1, 2, 11, 12]);

      // Canonical gateway that predates session.transcript (-32601) falls back cleanly.
      final olderCanonical = _Authority();
      olderCanonical.handler = (method, params) {
        if (method == 'session.transcript') {
          throw const _Refusal(-32601, 'Method not found');
        }
        if (method == 'session.history') {
          return {
            'messages': [
              {'row_id': 1, 'role': 'user', 'text': 'Fallback Q'},
            ],
          };
        }
        return olderCanonical.defaults(method, params);
      };
      final olderService = _service(olderCanonical);
      final olderStored = await olderService.openBotChat(
        const HermesBot(name: 'default', title: 'Older canonical bot'),
      );
      final fallbackPage = await olderService.getSessionMessagesPage(
        olderStored,
      );
      check(fallbackPage.honoredLatest).isFalse();
      check(fallbackPage.hasOlder).isFalse();
      check(fallbackPage.messages.length).equals(1);
      check(olderCanonical.calls('session.transcript')).length.equals(1);
      check(olderCanonical.calls('session.history')).length.equals(1);
      // An older page it will not read is no end of the history: the read
      // fails, and the chat keeps offering the page.
      await check(
        olderService.getSessionMessagesPage(olderStored, cursor: 'cur-1'),
      ).throws<StateError>();

      // Legacy socket (no session_authority) uses session.history directly.
      final legacy = _Authority()..readyPayload = const {};
      legacy.handler = (method, params) {
        if (method == 'session.resume') {
          return legacy.snapshot('legacy-bot');
        }
        if (method == 'session.history') {
          return {
            'messages': [
              {'row_id': 1, 'role': 'user', 'text': 'Legacy Q'},
            ],
          };
        }
        return legacy.defaults(method, params);
      };
      final legacyService = _service(legacy);
      final legacyStored = await legacyService.openBotChat(
        const HermesBot(name: 'default', title: 'Legacy bot'),
      );
      final legacyPage = await legacyService.getSessionMessagesPage(legacyStored);
      check(legacyPage.honoredLatest).isFalse();
      check(legacyPage.hasOlder).isFalse();
      check(legacyPage.messages.length).equals(1);
      check(legacy.calls('session.transcript')).isEmpty();
      check(legacy.calls('session.history')).length.equals(1);
    });

    // Pages that cycle back to a cursor already read never end: the whole
    // read stops rather than spinning.
    test('canonical Bot Chat stops a whole read whose cursors cycle', () async {
      final gateway = _Authority();
      var calls = 0;
      gateway.handler = (method, params) {
        if (method == 'session.transcript') {
          calls++;
          final cursor = params['cursor'];
          return {
            'rows': const <Object?>[],
            'next_cursor': cursor == 'c1' ? 'c2' : 'c1',
            'reset': false,
          };
        }
        if (method == 'session.history') {
          return {
            'messages': [
              {'row_id': 1, 'role': 'user', 'text': 'Q'},
            ],
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      // A complete read cannot be proven whole, so it says so rather than
      // handing an undo a prefix.
      await check(
        service.getCurrentSessionMessages(stored),
      ).throws<StateError>();
      check(calls < 10).isTrue();
    });

    // A page that holds no row but says more follows is gone on, not taken
    // for the end: a whole read must not stop at a prefix.
    test('canonical Bot Chat reads past an empty page that holds a cursor', () async {
      final gateway = _Authority();
      var empties = 0;
      gateway.handler = (method, params) {
        if (method == 'session.transcript') {
          switch (params['cursor']) {
            case null:
              return {
                'rows': [
                  {'row_kind': 'message', 'row_id': 1, 'role': 'user', 'text': 'Q'},
                ],
                'next_cursor': 'c1',
                'reset': false,
              };
            case 'c1':
              empties++;
              return {
                'rows': const <Object?>[],
                'next_cursor': 'c2',
                'reset': false,
              };
            case 'c2':
              return {
                'rows': [
                  {
                    'row_kind': 'message',
                    'row_id': 2,
                    'role': 'assistant',
                    'text': 'A',
                  },
                ],
                'next_cursor': null,
                'reset': false,
              };
          }
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final whole = await service.getCurrentSessionMessages(stored);
      check(whole.map((r) => r['row_id'])).deepEquals([1, 2]);
      check(empties).equals(1);
    });

    // A row this build cannot read is a row the chat would lose: the whole
    // read falls back to the session's own history instead of a prefix.
    test('canonical Bot Chat reads the history when a page holds a row it cannot read', () async {
      final gateway = _Authority();
      gateway.handler = (method, params) {
        if (method == 'session.transcript') {
          return {
            'rows': [
              {'row_kind': 'message', 'row_id': 1, 'role': 'user', 'text': 'Q'},
              null,
            ],
            'next_cursor': null,
            'reset': false,
          };
        }
        if (method == 'session.history') {
          return {
            'messages': [
              {'row_id': 1, 'role': 'user', 'text': 'Q'},
              {'row_id': 2, 'role': 'assistant', 'text': 'A'},
            ],
          };
        }
        return gateway.defaults(method, params);
      };
      final service = _service(gateway);
      final stored = await service.openBotChat(
        const HermesBot(name: 'default', title: 'Synthetic bot'),
      );

      final whole = await service.getCurrentSessionMessages(stored);
      check(whole.map((r) => r['row_id'])).deepEquals([1, 2]);
      check(gateway.calls('session.history')).length.equals(1);
    });

    test('honors CancelToken immediately on getSessionMessagesPage', () async {
      final gateway = _Authority();
      final service = _service(gateway);
      final token = CancelToken()..cancel('user switched chat');

      await check(
        service.getSessionMessagesPage('local-1', cancelToken: token),
      ).throws<DioException>();
    });
  });
}
