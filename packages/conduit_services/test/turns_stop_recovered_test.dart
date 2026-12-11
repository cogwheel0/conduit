@TestOn('vm')
library;

import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';

/// Stop on a Hermes Desktop turn the gateway runs with no stream here: the
/// chat the app reopened while the agent kept working, or one started on
/// another device. The app's own Stop interrupts it; so does `turns.stop`.
void main() {
  test('Stop interrupts a Hermes Desktop turn the app has open but does '
      'not stream', () async {
    final temporary = Directory.systemTemp.createTempSync('stop-recovered');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    gateway.answers['session.resume'] = (params) => {
      'session_id': 'rt-${params['session_id']}',
      'stored_session_id': params['session_id'],
      'running': true,
      'replay_epoch': 'epoch-1',
      'last_sequence': 0,
      'subscription_id': 'sub-1',
      'revision': 1,
      'execution_generation': 1,
      'pending': const <Object?>[],
      'prompts': const <Object?>[],
      'info': {'desktop_protocol': 'hermes-gateway-v1'},
    };
    final service = HermesDesktopApiService(
      config: HermesConfig(
        enabled: true,
        baseUrl: gateway.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.legacyToken,
        desktopCredentials: HermesDesktopCredentials(legacyToken: 'token'),
      ),
    );
    addTearDown(service.close);
    final runtime = await startTestCore(
      temporary,
      overrides: [
        hermesApiServiceProvider.overrideWith((ref) => service),
        hermesConfigProvider.overrideWith(_DesktopConfig.new),
      ],
    );
    addTearDown(runtime.dispose);
    final turns = TurnsService(
      runtime.container,
      EventBus(),
      followsAppChat: true,
    );
    addTearDown(turns.dispose);
    final now = DateTime.utc(2026, 12, 11);
    final chat = markNativeHermesConversation(
      Conversation(
        id: '${kHermesSessionConversationIdPrefix}stored-1',
        title: 'Tide tables',
        createdAt: now,
        updatedAt: now,
        metadata: const <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': 'stored-1',
        },
      ),
    );
    runtime.container.read(activeConversationProvider.notifier).set(chat);
    // The gateway says the session's turn runs: the app attached to it.
    await service.readQueue('stored-1');
    check(service.turnStateFor('stored-1'))
        .equals(HermesDesktopTurnState.running);

    await turns.stop(chat.id);

    check(gateway.calls.map((call) => call.$1)).contains('session.interrupt');
  });
}

final class _DesktopConfig extends HermesConfigController {
  @override
  HermesConfig build() => const HermesConfig(
    enabled: true,
    baseUrl: 'https://hermes.example',
    mode: HermesBackendMode.desktopGateway,
  );
}
