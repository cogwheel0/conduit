import 'package:checks/checks.dart';
import 'package:conduit_core/features/push/services/push_backend.dart';
import 'package:conduit_core/features/push/services/push_plugin_auto_update.dart';
import 'package:test/test.dart';

void main() {
  test('a plugin is older only by a plain version compare', () {
    for (final (installed, carried, older) in [
      ('1.4.0', '1.5.1', true),
      ('1.5', '1.5.1', true),
      ('1.10.0', '1.9.0', false),
      ('1.5.1', '1.5.1', false),
      ('1.6.0', '1.5.1', false),
      ('1.5.1-dev', '1.6.0', false),
      ('v1.4.0', '1.5.1', false),
      (null, '1.5.1', false),
      ('1.4.0', null, false),
    ]) {
      check(
        because: '$installed → $carried',
        pushPluginOlder(installed, carried),
      ).equals(older);
    }
  });

  group('whether Conduit updates a plugin by itself', () {
    final now = DateTime(2026, 12, 22, 12);
    PushPluginUpdateSkip? decide({
      bool automatic = true,
      bool updatable = true,
      String? installed = '1.4.0',
      String? carried = '1.5.1',
      bool busy = false,
      PushPluginUpdateFailure? failure,
      Duration? triedAgo,
    }) => pushPluginUpdateSkip(
      automatic: automatic,
      updatable: updatable,
      installed: installed,
      carried: carried,
      busy: busy,
      now: now,
      failure: failure,
      lastAttempt: triedAgo == null ? null : now.subtract(triedAgo),
    );

    // updatable: an Open WebUI admin, or a Hermes dashboard connection to
    // its own profile; not: an Open WebUI user, a Hermes gateway API
    // connection, another profile, or no plugin at all (LibreChat, Direct,
    // Apple have no probe that says so).
    for (final (name, skip, expected)
        in <(String, PushPluginUpdateSkip?, PushPluginUpdateSkip?)>[
          ('an older plugin an admin may replace', decide(), null),
          (
            'automatic updates off',
            decide(automatic: false),
            PushPluginUpdateSkip.switchedOff,
          ),
          (
            'an account that may not replace it',
            decide(updatable: false),
            PushPluginUpdateSkip.notUpdatable,
          ),
          (
            'the same version',
            decide(installed: '1.5.1'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a newer one: never a downgrade',
            decide(installed: '1.6.0'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a version that does not parse',
            decide(installed: 'dev'),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'no installed version',
            decide(installed: null),
            PushPluginUpdateSkip.notOlder,
          ),
          (
            'a Hermes reply of this app may be on its way',
            decide(busy: true),
            PushPluginUpdateSkip.busy,
          ),
          (
            'tried an hour ago in this app run',
            decide(triedAgo: const Duration(hours: 1)),
            PushPluginUpdateSkip.triedRecently,
          ),
          (
            'tried a day ago: the daily check tries again',
            decide(triedAgo: const Duration(days: 1)),
            null,
          ),
          (
            'an earlier app run failed: this run tries again',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.1',
                installed: '1.4.0',
              ),
            ),
            null,
          ),
          (
            'Hermes refused this version: only the user tries again',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.1',
                installed: '1.4.0',
                refused: true,
              ),
            ),
            PushPluginUpdateSkip.refused,
          ),
          (
            'a refusal of an older carried version does not hold back a newer',
            decide(
              failure: const PushPluginUpdateFailure(
                version: '1.5.0',
                installed: '1.4.0',
                refused: true,
              ),
            ),
            null,
          ),
        ]) {
      test(name, () => check(skip).equals(expected));
    }
  });

  test('an update that did not finish reads back as stored', () {
    const failure = PushPluginUpdateFailure(
      version: '1.5.1',
      installed: '1.4.0',
      refused: true,
    );
    check(PushPluginUpdateFailure.fromJson(failure.toJson())).equals(failure);
    check(PushPluginUpdateFailure.fromJson({'installed': '1.4.0'})).isNull();
  });
}
