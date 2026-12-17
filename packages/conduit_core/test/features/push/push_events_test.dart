import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/push_events.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:test/test.dart';

const _hermes = HermesPushTarget(
  connectionId: 'conn-1',
  label: 'Home Hermes',
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.responsesApi,
);

void main() {
  // Only a plugin from 1.1.0 on a Hermes from 0.21.6, which fires the prompt
  // hooks, pushes `waiting`.
  group('pushSubscriptionEvents asks a Hermes connection for waiting', () {
    const app = AppSettings(notificationWaitingEnabled: true);
    bool waiting({
      String? plugin = '1.1.2',
      String? hermes = '0.21.6',
      bool ifUnknown = false,
    }) => pushSubscriptionEvents(
      _hermes,
      app,
      pluginVersion: plugin,
      serverVersion: hermes,
      waitingIfUnknown: ifUnknown,
    ).contains('waiting');

    test('where both can send it', () {
      check(waiting()).isTrue();
      check(waiting(plugin: '1.1.0', hermes: '1.0.4')).isTrue();
    });

    test('not where either is too old', () {
      check(waiting(hermes: '0.21.4')).isFalse();
      check(waiting(plugin: '1.0.4')).isFalse();
    });

    test('with a version not known, as told', () {
      check(waiting(hermes: null)).isFalse();
      check(waiting(plugin: null)).isFalse();
      check(waiting(hermes: null, ifUnknown: true)).isTrue();
    });
  });

  // An older plugin drops `waiting`: the page says what it misses.
  group('pushHermesPluginNeedsWaitingUpdate', () {
    bool needs({
      PushTarget target = _hermes,
      String? plugin = '1.0.4',
      PushStatus status = PushStatus.on,
      bool waiting = true,
    }) => pushHermesPluginNeedsWaitingUpdate(
      PushTargetState(target: target, status: status, pluginVersion: plugin),
      waitingEnabled: waiting,
    );

    test('a working Hermes push whose plugin predates waiting', () {
      check(needs()).isTrue();
      check(needs(status: PushStatus.updateAvailable)).isTrue();
    });

    test('nothing to say otherwise', () {
      check(needs(plugin: '1.1.0')).isFalse();
      check(needs(plugin: null)).isFalse();
      check(needs(waiting: false)).isFalse();
      check(needs(status: PushStatus.failed)).isFalse();
      check(
        needs(
          target: const OpenWebUiPushTarget(accountId: 'a', label: 'Ada'),
        ),
      ).isFalse();
    });
  });
}
