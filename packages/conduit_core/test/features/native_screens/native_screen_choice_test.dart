import 'package:checks/checks.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:test/test.dart';

void main() {
  const tides = NativeScreenEntry('tides');
  const charts = NativeScreenEntry('charts');

  tearDown(PreferencesStore.debugReset);

  void stored(List<String>? chosen) => PreferencesStore.debugOverride(
    InMemoryKeyValueStore({PreferenceKeys.nativeScreens: ?chosen}),
  );

  test('only an iPhone running a build with native screens offers them', () {
    bool offered({
      bool built = true,
      bool iOS = true,
      bool iPhone = true,
      bool iOSAppOnMac = false,
    }) => nativeScreensOffered(
      built: built,
      iOS: iOS,
      iPhone: iPhone,
      iOSAppOnMac: iOSAppOnMac,
    );

    check(offered()).isTrue();
    check(because: 'an App Store build', offered(built: false)).isFalse();
    check(because: 'Android', offered(iOS: false, iPhone: false)).isFalse();
    check(because: 'an iPad', offered(iPhone: false)).isFalse();
    check(
      because: 'the iPhone app on a Mac',
      offered(iOSAppOnMac: true),
    ).isFalse();
  });

  test('a screen is native only where they are offered, and only once the '
      'person chose it', () {
    stored(['tides']);

    check(opensNatively(tides, offered: true)).isTrue();
    check(
      because: 'not chosen',
      opensNatively(charts, offered: true),
    ).isFalse();
    // A build without the flag keeps the choice and does not follow it.
    check(opensNatively(tides, offered: false)).isFalse();
  });

  test('with nothing stored, every screen is Flutter\'s', () {
    stored(null);
    check(opensNatively(tides, offered: true)).isFalse();

    // Before the store has loaded.
    PreferencesStore.debugReset();
    check(opensNatively(tides, offered: true)).isFalse();
  });
}
