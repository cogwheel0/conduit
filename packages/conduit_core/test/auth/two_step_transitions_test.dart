import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/auth/openwebui_two_step.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/librechat/services/librechat_errors.dart';
import 'package:test/test.dart';

typedef _Row = Map<String, dynamic>;

void main() {
  final fixture = jsonDecode(
    File('test/fixtures/two_step_transitions.json').readAsStringSync(),
  ) as _Row;
  for (final row in (fixture['openWebUi'] as List).cast<_Row>()) {
    test('Open WebUI ${row['case']}', () => _openWebUi(row));
  }
  for (final row in (fixture['libreChat'] as List).cast<_Row>()) {
    test('LibreChat ${row['case']}', () => _libreChat(row));
  }
}

void _openWebUi(_Row row) {
  OpenWebUiTwoStepChallenge challenge(String kind) =>
      OpenWebUiTwoStepChallenge.fromJson({
        'next_step': kind,
        'challenge_token': 'sample-step',
        'expires_in': 300,
      })!;
  final flow = OpenWebUiTwoStepFlow()
    ..begin(
      challenge(row['start'] as String),
      account: 'sample',
      serverId: 'first',
    );
  final original = flow.current!;
  for (final step in (row['steps'] as List).cast<_Row>()) {
    final pending = flow.current;
    switch (step['event']) {
      case 'actions':
        expect(
          OpenWebUiTwoStepAction.values
              .where(pending!.allows)
              .map((a) => a.name),
          step['allowed'],
        );
        expect(pending.allowsRecoveryCode, step['recovery']);
      case 'refused':
        final failure = classifyOpenWebUiTwoStepError(
          step['status'] as int,
          step['detail'],
        );
        expect(failure.name, step['failure']);
        flow.failed(pending!, failure);
      case 'redeemed':
        final next = challenge(step['next'] as String);
        if (step['failure'] != null) {
          expect(
            () => flow.redeemed(pending!, next),
            throwsA(
              isA<OpenWebUiTwoStepException>().having(
                (e) => e.failure.name,
                'failure',
                step['failure'],
              ),
            ),
          );
        } else {
          flow.redeemed(pending!, next);
          expect(flow.current!.challenge, same(next));
          expect(flow.current!.account, original.account);
          expect(flow.current!.serverId, original.serverId);
          expect(flow.canAnswer(pending), isFalse);
        }
      case 'verified':
        final session = OpenWebUiTwoStepSession(
          token: 'sample-session',
          recoveryCodes: (step['codes'] as List).cast<String>(),
        );
        expect(flow.holdForRecoveryCodes(pending!, session), step['hold']);
        expect(
          flow.current!.issued,
          step['hold'] == true ? same(session) : isNull,
        );
      case 'commit':
      case 'sessionRejected':
        expect(flow.beginCommit(pending!), isTrue);
        expect(flow.beginCommit(pending), isFalse);
        flow.endCommit(pending, retry: step['retry'] == true);
      case 'cancel':
      case 'newSession':
        flow.cancel();
      case 'replace':
        flow.begin(
          original.challenge,
          account: original.account,
          serverId: original.serverId,
        );
      case 'lateAnswer':
        expect(
          () => flow.holdForRecoveryCodes(
            original,
            const OpenWebUiTwoStepSession(token: 'late'),
          ),
          throwsA(
            isA<OpenWebUiTwoStepException>().having(
              (e) => e.failure,
              'failure',
              OpenWebUiTwoStepFailure.expired,
            ),
          ),
        );
        flow.failed(original, OpenWebUiTwoStepFailure.expired);
        expect(flow.beginCommit(original), isFalse);
      case 'server':
        flow.selectServer(step['id'] as String);
      default:
        fail('Unknown event ${step['event']}');
    }
    if (step.containsKey('stage')) {
      final current = flow.current;
      expect(
        current?.issued != null
            ? 'recoveryCodes'
            : current?.challenge.kind.name,
        step['stage'],
      );
    }
  }
}

void _libreChat(_Row row) {
  final start = DateTime.utc(2026);
  final flow = LibreChatTwoFactorFlow('sample-flow', start);
  for (final step in (row['steps'] as List).cast<_Row>()) {
    switch (step['event']) {
      case 'input':
        final input = LibreChatTwoFactorFlow.input(
          step['text'] as String,
          backup: step['backup'] as bool,
        );
        expect(input?.field, step['field']);
        expect(input?.value, step['value']);
      case 'check':
        final now = start.add(Duration(milliseconds: step['elapsedMs'] as int));
        expect(
          flow.canVerify(now, current: step['current'] as bool),
          step['active'],
        );
      case 'refused':
        final error = LibreChatApiException(
          statusCode: step['status'] as int,
          message: step['message'] as String,
        );
        expect(flow.refused(error).name, step['failure']);
      case 'accepted':
        expect(flow.consume(), step['consume']);
      case 'cancel':
        flow.cancel();
      default:
        fail('Unknown event ${step['event']}');
    }
    if (step.containsKey('active')) expect(flow.active, step['active']);
  }
}
