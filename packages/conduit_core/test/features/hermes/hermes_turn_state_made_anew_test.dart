import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A generator first runs once its stream is listened to. One that reads what
/// it depends on in there does so too late when it is made anew before that,
/// as by another chat opened: nobody catches what it throws.
void main() {
  test('a turn\'s state made anew at once, as another chat opens, throws '
      'nothing', () async {
    final errors = <Object>[];
    await runZonedGuarded(() async {
      final container = ProviderContainer(
        overrides: [
          hermesApiServiceProvider.overrideWithValue(null),
          activeConversationProvider.overrideWithBuild((_, _) => null),
        ],
      );
      container.listen(hermesDesktopTurnStateProvider, (_, _) {});
      container
        ..invalidate(hermesDesktopTurnStateProvider)
        ..read(hermesDesktopTurnStateProvider);
      await pumpEventQueue();
      check(container.read(hermesDesktopTurnStateProvider).value)
          .equals(HermesDesktopTurnState.idle);
      container.dispose();
      await pumpEventQueue();
    }, (error, _) => errors.add(error));
    check(errors).isEmpty();
  });

  test('a turn\'s state stays known as its chat gets a title', () async {
    final service = HermesDesktopApiService(
      config: const HermesConfig(
        enabled: true,
        baseUrl: 'https://hermes.example',
        mode: HermesBackendMode.desktopGateway,
      ),
    );
    addTearDown(service.close);
    final container = ProviderContainer(
      overrides: [
        hermesApiServiceProvider.overrideWithValue(service),
        activeConversationProvider.overrideWithBuild((_, _) => null),
      ],
    );
    addTearDown(container.dispose);
    final chat = container.read(activeConversationProvider.notifier);
    Conversation named(String title) => markNativeHermesConversation(
      Conversation(
        id: 'local:hermes_s1',
        title: title,
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        metadata: const {'hermesSessionId': 's1'},
      ),
    );
    chat.set(named('Tides'));
    final known = <bool>[];
    container.listen(
      hermesDesktopTurnStateProvider,
      (_, state) => known.add(state is AsyncData),
    );
    await container.read(hermesDesktopTurnStateProvider.future);
    known.clear();
    chat.set(named('Tide tables'));
    await pumpEventQueue();
    check(known).isEmpty();
  });
}
