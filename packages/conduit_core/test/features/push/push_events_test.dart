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

  // What a Hermes connection's push page asks to update so a chat waiting
  // for the user can push: the plugin first, then Hermes.
  group('pushHermesWaitingUpdate', () {
    const owui = OpenWebUiPushTarget(accountId: 'a', label: 'Ada');
    final cases = <String, (PushTargetState, bool, HermesWaitingUpdate?)>{
      'plugin old': (_state(plugin: '1.0.4'), true, HermesWaitingUpdate.plugin),
      'plugin new on disk, waiting for a restart': (
        _state(plugin: '1.0.4').copyWith(installedPluginVersion: '1.2.0'),
        true,
        null,
      ),
      'plugin and Hermes old': (
        _state(plugin: '1.0.4', hermes: '0.21.4'),
        true,
        HermesWaitingUpdate.plugin,
      ),
      'plugin new, Hermes old': (
        _state(hermes: '0.21.4'),
        true,
        HermesWaitingUpdate.hermes,
      ),
      'plugin new, Hermes old, update available': (
        _state(hermes: '0.21.4', status: PushStatus.updateAvailable),
        true,
        HermesWaitingUpdate.hermes,
      ),
      'both new': (_state(), true, null),
      'plugin unknown': (_state(plugin: null, hermes: '0.21.4'), true, null),
      'Hermes unknown': (_state(hermes: null), true, null),
      'Hermes unreadable': (_state(hermes: 'nightly'), true, null),
      'switch off': (_state(hermes: '0.21.4'), false, null),
      'push off': (
        _state(hermes: '0.21.4', status: PushStatus.off),
        true,
        null,
      ),
      'push failed': (
        _state(plugin: '1.0.4', status: PushStatus.failed),
        true,
        null,
      ),
      'Open WebUI': (
        PushTargetState(
          target: owui,
          status: PushStatus.on,
          pluginVersion: '1.0.0',
          serverVersion: '0.6.0',
        ),
        true,
        null,
      ),
    };
    for (final MapEntry(key: name, value: (target, waiting, says))
        in cases.entries) {
      test(name, () {
        check(pushHermesWaitingUpdate(target, waitingEnabled: waiting))
            .equals(says);
      });
    }
  });
}

PushTargetState _state({
  String? plugin = '1.1.2',
  String? hermes = '0.21.6',
  PushStatus status = PushStatus.on,
}) => PushTargetState(
  target: _hermes,
  status: status,
  pluginVersion: plugin,
  serverVersion: hermes,
);
