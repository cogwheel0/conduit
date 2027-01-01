import 'package:checks/checks.dart';
import 'package:conduit_core/features/release_notes/models/release_note.dart';
import 'package:conduit_core/features/release_notes/release_notes_banner_controller.dart';
import 'package:conduit_core/features/release_notes/release_notes_bootstrap.dart';
import 'package:conduit_core/features/release_notes/release_notes_coordination.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

ReleaseNote _note(String version) => ReleaseNote(
  version: version,
  title: 'Release $version',
  intro: 'Intro $version',
  bullets: ['Bullet $version'],
);

/// Records what the coordination logic asks the UI to do.
final class _Banner {
  final shown = <ReleaseNotesBannerData>[];
  var cleared = 0;

  void show(ReleaseNotesBannerData data) => shown.add(data);
  void clear() => cleared++;
}

void main() {
  late InMemoryKeyValueStore store;

  setUp(() {
    store = InMemoryKeyValueStore();
    PreferencesStore.debugOverride(store);
  });

  tearDown(PreferencesStore.debugReset);

  group('captureReleaseNotesInstallProvenance', () {
    // What an install of 4.4.0 or older leaves, with [backend] in charge. Its
    // first start had nothing set up yet.
    Future<String?> lastSeenAfterStart({
      PreferredBackend? backend,
      bool directConfigured = false,
      String? recorded,
    }) async {
      PreferencesStore.debugOverride(store = InMemoryKeyValueStore());
      await store.setBool(
        PreferenceKeys.releaseNotesExistingInstallAtBootstrap,
        false,
      );
      if (backend != null) {
        await store.setString(PreferenceKeys.preferredBackend, backend.name);
      }
      if (directConfigured) {
        await store.setBool(PreferenceKeys.directConnectionsConfigured, true);
      }
      if (recorded != null) {
        await store.setString(PreferenceKeys.lastSeenReleaseVersion, recorded);
      }
      await captureReleaseNotesInstallProvenance();
      return readReleaseNotesLastSeenVersion();
    }

    test('LibreChat in charge with no version recorded is an update', () async {
      check(await lastSeenAfterStart(backend: PreferredBackend.libreChat))
          .equals('4.4.0');
    });

    test('so is an Apple model in charge, which saves no connection', () async {
      check(await lastSeenAfterStart(backend: PreferredBackend.direct))
          .equals('4.4.0');
    });

    test('a recorded version stays', () async {
      check(
        await lastSeenAfterStart(
          backend: PreferredBackend.libreChat,
          recorded: '4.3.5',
        ),
      ).equals('4.3.5');
    });

    test('the others recorded theirs: without one, nothing was used', () async {
      for (final backend in [
        PreferredBackend.owui,
        PreferredBackend.hermes,
        PreferredBackend.unset,
      ]) {
        check(await lastSeenAfterStart(backend: backend)).isNull();
      }
      check(
        await lastSeenAfterStart(
          backend: PreferredBackend.direct,
          directConfigured: true,
        ),
      ).isNull();
    });

    test('a fresh installation stays one, also when it is closed before the '
        'backend it chose can be used', () async {
      for (final backend in [PreferredBackend.libreChat, PreferredBackend.direct]) {
        PreferencesStore.debugOverride(store = InMemoryKeyValueStore());
        await captureReleaseNotesInstallProvenance();
        check(readReleaseNotesLastSeenVersion()).isNull();
        await store.setString(PreferenceKeys.preferredBackend, backend.name);
        await captureReleaseNotesInstallProvenance();
        check(because: backend.name, readReleaseNotesLastSeenVersion())
            .isNull();
      }
    });
  });

  group('readReleaseNotesLastSeenVersion', () {
    test('is the stored version, trimmed', () async {
      await store.setString(PreferenceKeys.lastSeenReleaseVersion, ' 3.3.1 ');
      check(readReleaseNotesLastSeenVersion()).equals('3.3.1');
    });

    test('is null on a fresh install', () async {
      await store.setBool(
        PreferenceKeys.releaseNotesExistingInstallAtBootstrap,
        false,
      );
      check(readReleaseNotesLastSeenVersion()).isNull();
    });

    test(
      'is the legacy baseline for an install that predates the marker',
      () async {
        await store.setBool(
          PreferenceKeys.releaseNotesExistingInstallAtBootstrap,
          true,
        );
        check(readReleaseNotesLastSeenVersion()).equals('3.4.3');
      },
    );
  });

  group('applyReleaseNotesDecision', () {
    test('a fresh install records the version and shows nothing', () async {
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.2',
        lastSeenVersion: null,
        notes: [_note('3.3.2')],
        isActive: () => true,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).isEmpty();
      check(banner.cleared).equals(1);
      check(store.getString(PreferenceKeys.lastSeenReleaseVersion))
          .equals('3.3.2');
      check(store.containsKey(PreferenceKeys.releaseNotesBannerPreviousVersion))
          .isFalse();
    });

    test('an update shows the banner and remembers where it began', () async {
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.2',
        lastSeenVersion: '3.3.1',
        notes: [_note('3.3.2'), _note('3.3.1')],
        isActive: () => true,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).length.equals(1);
      check(banner.shown.single.currentVersion).equals('3.3.2');
      check(banner.shown.single.notes.map((note) => note.version))
          .deepEquals(['3.3.2']);
      check(store.getString(PreferenceKeys.releaseNotesBannerPreviousVersion))
          .equals('3.3.1');
      check(store.getString(PreferenceKeys.lastSeenReleaseVersion))
          .equals('3.3.2');
    });

    test(
      'an unmounted caller still records the version but not the banner',
      () async {
        final banner = _Banner();

        await applyReleaseNotesDecision(
          currentVersion: '3.3.2',
          lastSeenVersion: '3.3.1',
          notes: [_note('3.3.2')],
          isActive: () => false,
          showBanner: banner.show,
          clearBanner: banner.clear,
        );

        check(banner.shown).isEmpty();
        check(store.getString(PreferenceKeys.lastSeenReleaseVersion))
            .equals('3.3.2');
      },
    );

    test('a relaunch brings the banner back until it is dismissed', () async {
      await store.setString(PreferenceKeys.lastSeenReleaseVersion, '3.3.2');
      await store.setString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
        '3.3.1',
      );
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.2',
        lastSeenVersion: '3.3.2',
        notes: [_note('3.3.2')],
        isActive: () => true,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).length.equals(1);
      check(banner.cleared).equals(0);
      check(store.getString(PreferenceKeys.releaseNotesBannerPreviousVersion))
          .equals('3.3.1');
    });

    test('an unmounted caller leaves the banner alone on a relaunch', () async {
      await store.setString(PreferenceKeys.lastSeenReleaseVersion, '3.3.2');
      await store.setString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
        '3.3.1',
      );
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.2',
        lastSeenVersion: '3.3.2',
        notes: [_note('3.3.2')],
        isActive: () => false,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).isEmpty();
      check(banner.cleared).equals(0);
    });

    test('a relaunch with no pending banner clears any stale one', () async {
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.2',
        lastSeenVersion: '3.3.2',
        notes: [_note('3.3.2')],
        isActive: () => true,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).isEmpty();
      check(banner.cleared).equals(1);
    });

    test('a version without a bundled note clears the banner marker', () async {
      await store.setString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
        '3.3.0',
      );
      final banner = _Banner();

      await applyReleaseNotesDecision(
        currentVersion: '3.3.3',
        lastSeenVersion: '3.3.2',
        notes: [_note('3.3.2')],
        isActive: () => true,
        showBanner: banner.show,
        clearBanner: banner.clear,
      );

      check(banner.shown).isEmpty();
      check(banner.cleared).equals(1);
      check(store.containsKey(PreferenceKeys.releaseNotesBannerPreviousVersion))
          .isFalse();
      check(store.getString(PreferenceKeys.lastSeenReleaseVersion))
          .equals('3.3.3');
    });
  });

  group('releaseNotesBannerProvider', () {
    test('show and clear replace the banner data', () {
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final controller = container.read(releaseNotesBannerProvider.notifier);

      check(container.read(releaseNotesBannerProvider)).isNull();
      controller.show(
        ReleaseNotesBannerData(
          currentVersion: '3.3.2',
          notes: [_note('3.3.2')],
        ),
      );
      check(container.read(releaseNotesBannerProvider)).isNotNull();
      controller.clear();
      check(container.read(releaseNotesBannerProvider)).isNull();
    });

    test('dismiss clears the banner and forgets where it began', () async {
      await store.setString(
        PreferenceKeys.releaseNotesBannerPreviousVersion,
        '3.3.1',
      );
      final container = ProviderContainer();
      addTearDown(container.dispose);
      final controller = container.read(releaseNotesBannerProvider.notifier)
        ..show(
          ReleaseNotesBannerData(
            currentVersion: '3.3.2',
            notes: [_note('3.3.2')],
          ),
        );

      await controller.dismiss();

      check(container.read(releaseNotesBannerProvider)).isNull();
      check(store.containsKey(PreferenceKeys.releaseNotesBannerPreviousVersion))
          .isFalse();
    });
  });
}
