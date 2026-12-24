import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart';
import 'package:conduit_core/features/hermes/models/hermes_chat_input.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_answer_errors.dart';
import 'package:conduit_core/features/hermes/services/hermes_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart';
import 'package:conduit_core/features/hermes/services/hermes_run_transport.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

final _request = RequestOptions(path: '/v1/responses');

HermesApiException _refused(int status, [String? code]) => HermesApiException(
  requestOptions: _request,
  statusCode: status,
  code: code,
);

DioException _failed(DioExceptionType type, [Object? cause]) =>
    DioException(requestOptions: _request, type: type, error: cause);

/// Answers every request with [status] and [body].
final class _Server implements HttpClientAdapter {
  _Server(this.status, this.body);

  final int status;
  final Object body;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );

  @override
  void close({bool force = false}) {}
}

void main() {
  group('a start that failed may have run', () {
    const hangup = HttpException(
      'Connection closed before full header was received',
    );
    for (final (what, error, mayHaveRun) in [
      ('refused by Hermes', _refused(403, 'permission_denied'), false),
      ('refused without a code', _refused(422), false),
      ('refused while it restarts', _refused(503, 'runtime_draining'), false),
      ("a proxy's 502", _refused(502), true),
      ('a 500 without a word', _refused(500), true),
      ("a proxy's 504", _refused(504), true),
      ('a request timeout of the server', _refused(408), true),
      for (final (said, number, mayHaveRun) in [
        ('Connection refused', 61, false),
        ('Connection refused', 111, false),
        ('No route to host', 65, false),
        ('No route to host', 113, false),
        ('Network is unreachable', 101, false),
        ('Connection failed', 1, false),
        ("Failed host lookup: 'hermes.example'", 8, false),
        // Of a connection that was made: Hermes can have read the request.
        ('Write failed', 32, true),
        ('Connection reset by peer', 54, true),
        ('Connection reset by peer', 104, true),
        ('Write failed', 65, true),
        ('Something new', null, true),
      ])
        (
          'a socket that says $said ($number)',
          _failed(
            DioExceptionType.connectionError,
            SocketException(
              said,
              osError: number == null ? null : OSError(said, number),
            ),
          ),
          mayHaveRun,
        ),
      ('never connected', _failed(DioExceptionType.connectionTimeout), false),
      (
        'no handshake',
        _failed(DioExceptionType.unknown, const HandshakeException('no')),
        false,
      ),
      (
        'hung up on after it was sent',
        _failed(DioExceptionType.connectionError, hangup),
        true,
      ),
      (
        'a socket that broke',
        _failed(DioExceptionType.unknown, const SocketException('reset')),
        true,
      ),
      ('no answer', _failed(DioExceptionType.receiveTimeout), true),
      ('half sent', _failed(DioExceptionType.sendTimeout), true),
      ('an answer nobody can read', const FormatException('no'), true),
      ('one too large', const HermesStreamGuardException('no'), true),
      (
        "the Desktop gateway's before the prompt",
        const HermesDesktopRpcException('no', timedOut: true),
        false,
      ),
      ("Conduit's own", StateError('no'), false),
    ]) {
      test('$what: $mayHaveRun', () {
        check(hermesMayHaveRun(error, HermesTurnStart.sent)).equals(mayHaveRun);
        check(hermesMayHaveRun(error, HermesTurnStart.accepted)).isTrue();
        check(hermesMayHaveRun(error, HermesTurnStart.notSent)).isFalse();
      });
    }
  });

  group('once Hermes took the turn', () {
    Future<ChatMessage> run({
      required Future<({String text, String status})?> Function() look,
      bool sessionFails = false,
      bool accepted = true,
    }) async {
      var message = ChatMessage(
        id: 'm',
        role: 'assistant',
        content: '',
        timestamp: DateTime(2026),
      );
      await dispatchHermesTurn(
        startTurn: (_) async => HermesResponseStream(
          events: Stream.value(const HermesResponseCreated('resp-1')),
          promptAccepted: () => accepted,
        ),
        sensitiveValues: const [],
        recoverResponse: (_, _, _, _) => look(),
        registry: HermesRunRegistry(),
        assistantMessageId: 'm',
        onSessionEstablished: (_) {
          if (sessionFails) throw StateError('no');
        },
        appendContent: (_) {},
        appendStatus: (_) {},
        updateMessage: (update) => message = update(message),
        finishStreaming: () {},
        completeStreamingUi: () {},
      );
      return message;
    }

    test('no failed look-up says otherwise, nor offers a retry', () async {
      for (final error in [
        _refused(401),
        _refused(404, 'not_found'),
        _refused(503, 'runtime_draining'),
        _refused(429),
      ]) {
        final message = await run(look: () => throw error);
        check(message.error!.failure!.known)
            .equals(AnswerErrorCode.hermesUnsure);
        check(hermesErrorSurfaceOf(message)).isNull();
      }
    });

    test('its end is told by what Hermes says of it', () async {
      for (final (status, code) in [
        ('cancelled', AnswerErrorCode.cutOff),
        ('failed', AnswerErrorCode.serverProblem),
        ('interrupted', AnswerErrorCode.hermesUnsure),
        ('unknown', AnswerErrorCode.hermesUnsure),
      ]) {
        final message = await run(look: () async => (text: '', status: status));
        check(because: status, message.error!.failure!.known).equals(code);
      }
    });

    test('a session that cannot be set up does not undo it', () async {
      Future<AnswerErrorCode?> failed(bool accepted) async => (await run(
        look: () async => null,
        sessionFails: true,
        accepted: accepted,
      )).error!.failure!.known;
      check(await failed(true)).equals(AnswerErrorCode.hermesUnsure);
      check(await failed(false)).equals(AnswerErrorCode.unknown);
    });
  });

  group('a refusal is told by what it is', () {
    const source = AnswerSource('Hermes');

    test('in words of its own where no advice fits', () {
      for (final code in [
        HermesApiErrorCode.admissionConflict,
        HermesApiErrorCode.idempotencyKeyConflict,
        HermesApiErrorCode.staleGeneration,
        HermesApiErrorCode.approvalNotPending,
      ]) {
        final error = hermesAnswerErrorOf(_refused(409, code), source)!;
        check(because: code, error.failure).isNull();
        check(error.content!).not((it) => it.contains('again'));
      }
    });

    test('as a deleted chat, however the gateway says it', () {
      for (final error in const [
        HermesDesktopRpcException('gone', code: 4007),
        HermesDesktopRpcException('gone', data: {'reason': 'not_found'}),
      ]) {
        check(hermesAnswerErrorOf(error, source)!.failure!.known)
            .equals(AnswerErrorCode.hermesChatGone);
      }
    });

    test('without a key that stands across the cut', () async {
      const key = 'tide-table-9f3k2-lantern-row';
      final service = HermesApiService(
        config: const HermesConfig(
          enabled: true,
          baseUrl: 'http://hermes.example',
          apiKey: key,
        ),
        dio: Dio()
          ..httpClientAdapter = _Server(403, {
            'error': {'message': '${'x' * 500} $key'},
          }),
      );
      Object? refusal;
      try {
        await service.streamResponseWithReasoning(HermesChatInput.text('hi'));
      } catch (error) {
        refusal = error;
      }
      final error = hermesAnswerErrorOf(
        refusal!,
        source,
        sensitiveValues: service.config.sensitiveValues,
      )!;
      check(error.failure!.words!)
        ..startsWith('xxx')
        ..not((it) => it.contains('tide'));
      check(error.content!).not((it) => it.contains('tide'));
    });

    test('without a token renewed since its reader was set up', () async {
      HermesDesktopTokenSet tokens(String name, DateTime until) =>
          HermesDesktopTokenSet(
            accessToken: '$name-access',
            refreshToken: '$name-refresh',
            expiresAt: until,
          );
      final service = HermesDesktopApiService(
        config: HermesConfig(
          enabled: true,
          baseUrl: 'https://hermes.example',
          mode: HermesBackendMode.desktopGateway,
          desktopAuthKind: HermesDesktopAuthKind.nativePkce,
          desktopCredentials: HermesDesktopCredentials(
            nativeTokens: tokens('old', DateTime.utc(2020)),
          ),
        ),
        // Another client of the same tokens renewed them.
        readStoredTokens: () async => tokens('new', DateTime.utc(2100)),
        dio: Dio()..httpClientAdapter = _Server(200, const {
            'auth_required': true,
            'gateway_running': true,
          }),
      );
      addTearDown(service.close);
      final secrets = hermesSentSecrets(service);
      check(secrets).not((it) => it.contains('new-access'));
      await service.listSkills().then((_) {}, onError: (_) {});
      check(secrets)
        ..contains('old-access')
        ..contains('new-access')
        ..contains('new-refresh');
    });
  });
}
