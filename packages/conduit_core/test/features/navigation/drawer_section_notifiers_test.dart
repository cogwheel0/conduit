import 'package:checks/checks.dart';
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

void main() {
  late ProviderContainer container;

  setUp(() async {
    PreferencesStore.installLoader(() async => InMemoryKeyValueStore());
    await PreferencesStore.ensureInitialized();
    addTearDown(PreferencesStore.debugReset);
    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  test('a toggle while a set is being stored is the one that stays', () async {
    final pinned = container.read(showPinnedProvider.notifier);

    final storing = pinned.set(true);
    pinned.toggle();
    await storing;

    check(container.read(showPinnedProvider)).isFalse();
    check(
      PreferencesStore.getBool(PreferenceKeys.drawerShowPinned),
    ).equals(false);
  });

  test('sets the store refuses throw and leave what is stored, however many '
      'were out at once', () async {
    final recent = container.read(showRecentProvider.notifier);
    // A full sign-out refuses preference writes while it clears the data.
    await PreferencesStore.blockWritesForAppDataClear();

    await check(recent.set(false)).throws<StateError>();
    check(container.read(showRecentProvider)).isTrue();
    await check(
      Future.wait([recent.set(false), recent.set(true)]),
    ).throws<StateError>();
    check(container.read(showRecentProvider)).isTrue();
    await check(
      Future.wait([recent.set(true), recent.set(false)]),
    ).throws<StateError>();
    check(container.read(showRecentProvider)).isTrue();
  });
}
