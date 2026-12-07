import 'package:checks/checks.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:riverpod/riverpod.dart';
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

  test('Archived chats may be chosen, under the id the choice is kept by', () {
    check(nativeScreenEntries.map((entry) => entry.id)).contains(
      'archived_chats',
    );
    check(archivedChatsScreen.id).equals('archived_chats');
  });

  group('choosing in Labs', () {
    ProviderContainer containerOffering(bool offered) {
      final container = ProviderContainer(
        overrides: [
          nativeScreensOfferedProvider.overrideWith((ref) async => offered),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('is stored device-wide, keeping the choices a build does not know, '
        'and undone the same way', () async {
      stored(['from-a-newer-build']);
      final container = containerOffering(true);
      final choices = container.read(nativeScreenChoicesProvider.notifier);

      await choices.choose(tides, native: true);
      check(
        PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
      ).isNotNull().deepEquals(['from-a-newer-build', 'tides']);
      check(opensNatively(tides, offered: true)).isTrue();

      await choices.choose(tides, native: false);
      check(
        PreferencesStore.getStringList(PreferenceKeys.nativeScreens),
      ).isNotNull().deepEquals(['from-a-newer-build']);
      check(container.read(nativeScreenChoicesProvider)).deepEquals({
        'from-a-newer-build',
      });
    });

    test('a screen reads as native once chosen, where they are offered',
        () async {
      stored(null);
      final container = containerOffering(true);
      await container.read(nativeScreensOfferedProvider.future);
      final chosen = container.listen(
        nativeScreenChosenProvider(tides),
        (_, _) {},
      );
      check(chosen.read()).isFalse();

      await container
          .read(nativeScreenChoicesProvider.notifier)
          .choose(tides, native: true);
      check(chosen.read()).isTrue();
      check(container.read(nativeScreenChosenProvider(charts))).isFalse();
    });

    test('a build that does not offer them keeps the choice and does not '
        'follow it', () async {
      stored(['tides']);
      final container = containerOffering(false);
      await container.read(nativeScreensOfferedProvider.future);

      check(container.read(nativeScreenChosenProvider(tides))).isFalse();
      check(container.read(nativeScreenChoicesProvider)).deepEquals({'tides'});
    });
  });

  test('with nothing stored, every screen is Flutter\'s', () {
    stored(null);
    check(opensNatively(tides, offered: true)).isFalse();

    // Before the store has loaded.
    PreferencesStore.debugReset();
    check(opensNatively(tides, offered: true)).isFalse();
  });
}
