import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/services/push_events.dart';
import 'package:test/test.dart';

const _hermes = HermesPushTarget(
  connectionId: 'conn-1',
  label: 'Home Hermes',
  baseUrl: 'https://hermes.example',
  mode: HermesBackendMode.responsesApi,
);

void main() {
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
