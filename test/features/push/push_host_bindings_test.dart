import 'dart:async';
import 'dart:io';

import 'package:conduit/features/push/push_host_bindings.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/platform/mobile_push_platform.dart';
import 'package:conduit/shared/theme/theme_providers.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/l10n/core_strings_locale.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show optimizedStorageServiceProvider;
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('the bundled Open WebUI function loads with its version', () async {
    final source = await loadBundledConduitPushFunction();
    final template = File('server-plugins/openwebui/conduit_push.template.py')
        .readAsStringSync();
    final version = RegExp(
      r'^version: (.+)$',
      multiLine: true,
    ).firstMatch(template)!.group(1)!.trim();

    expect(source, isNotNull);
    expect(source!.version, version);
    expect(source.description, isNotEmpty);
  });

  test('every language has every push string', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final strings = pushDisplayStrings(lookupAppLocalizations(locale));
      expect(strings.keys.toSet(), kPushDefaultStrings.keys.toSet());
      expect(
        strings.values.where((value) => value.trim().isEmpty),
        isEmpty,
        reason: '$locale',
      );
    }
    expect(
      pushDisplayStrings(lookupAppLocalizations(const Locale('en'))),
      kPushDefaultStrings,
    );
  });

  test('push strings are read again when the device changes its language, '
      'with System chosen', () async {
    final languages = StateProvider<List<String>>((ref) => const ['en']);
    final container = ProviderContainer(
      overrides: [
        appLocaleProvider.overrideWithBuild((ref, notifier) => null),
        systemLanguageTagsProvider.overrideWith((ref) => ref.watch(languages)),
        pushLocalizedStringsProvider.overrideWith(currentPushDisplayStrings),
      ],
    );
    addTearDown(container.dispose);
    var reads = 0;
    container.listen(pushLocalizedStringsProvider, (_, _) => reads++);

    container.read(languages.notifier).state = const ['fr'];
    await pumpEventQueue();

    expect(reads, 1);
    expect(
      container.read(pushLocalizedStringsProvider),
      pushDisplayStrings(lookupAppLocalizations(const Locale('fr'))),
    );
  });

  test('push strings follow a language just chosen, before the choice is on '
      'the device', () async {
    // What the device still holds while the write is under way.
    final preferences = InMemoryKeyValueStore({
      PreferenceKeys.localeCode: 'de',
    });
    PreferencesStore.debugOverride(preferences);
    addTearDown(PreferencesStore.debugReset);
    final storage = _HeldLocaleStorage();
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        systemLanguageTagsProvider.overrideWithValue(const ['en']),
        pushLocalizedStringsProvider.overrideWith(currentPushDisplayStrings),
      ],
    );
    addTearDown(container.dispose);
    Map<String, String> strings(String language) =>
        pushDisplayStrings(lookupAppLocalizations(Locale(language)));
    container.listen(pushLocalizedStringsProvider, (_, _) {});
    expect(container.read(pushLocalizedStringsProvider), strings('de'));

    for (final (chosen, expected) in [
      (const Locale('fr'), 'fr'),
      (null, 'en'),
    ]) {
      final writing = container
          .read(appLocaleProvider.notifier)
          .setLocale(chosen);
      await pumpEventQueue();

      expect(container.read(pushLocalizedStringsProvider), strings(expected));
      expect(preferences.getString(PreferenceKeys.localeCode), 'de');
      storage.release();
      await writing;
    }
  });

  group('MobilePushPlatform', () {
    test('a build without the native bridge has no transports', () async {
      expect(await MobilePushPlatform().availableTransports(), isEmpty);
    });

    test('turns pigeon callbacks into core events', () async {
      final platform = MobilePushPlatform();
      final events = <PushPlatformEvent>[];
      final subscription = platform.events.listen(events.add);
      platform
        ..onToken(
          PlatformPushToken(
            transport: PlatformPushTransport.fcm,
            token: 'token',
            app: 'app.cogwheel.conduit',
            env: 'prod',
          ),
        )
        ..onTestReceived('sid', 'nonce')
        ..onUnregistered('sid')
        ..onUnifiedPushEndpoint('sid', 'https://up.example/x')
        ..onForegroundPush(
          PlatformPushMessage(sid: 'sid', scope: 'owui:a', payloadJson: '{}'),
        )
        ..onTap(PlatformPushTap(scope: 'owui:a', payloadJson: '{}'));
      await pumpEventQueue();
      await subscription.cancel();

      expect(events, hasLength(6));
      final token = (events[0] as PushTokenEvent).token;
      expect(token.transport, PushTransport.fcm);
      expect(token.env, 'prod');
      expect((events[1] as PushTestReceivedEvent).nonce, 'nonce');
      expect((events[2] as PushUnregisteredEvent).sid, 'sid');
      expect(
        (events[3] as PushUnifiedPushEndpointEvent).endpoint,
        'https://up.example/x',
      );
      expect((events[4] as PushForegroundEvent).message.scope, 'owui:a');
      expect((events[5] as PushTapEvent).tap.scope, 'owui:a');
    });

    test('events from before any listener reach the first one', () async {
      final platform = MobilePushPlatform()
        ..onForegroundPush(
          PlatformPushMessage(sid: 'sid', scope: 'owui:a', payloadJson: '{}'),
        )
        ..onTap(PlatformPushTap(scope: 'owui:b', payloadJson: '{}'));
      final first = <PushPlatformEvent>[];
      final second = <PushPlatformEvent>[];
      final subscriptions = [
        platform.events.listen(first.add),
        platform.events.listen(second.add),
      ];
      platform.onTestReceived('sid', 'nonce');
      await pumpEventQueue();
      for (final subscription in subscriptions) {
        await subscription.cancel();
      }

      expect(first, hasLength(3));
      expect((first[0] as PushForegroundEvent).message.scope, 'owui:a');
      expect((first[1] as PushTapEvent).tap.scope, 'owui:b');
      expect(first[2], isA<PushTestReceivedEvent>());
      // Held events are delivered once; later listeners only see new ones.
      expect(second.single, isA<PushTestReceivedEvent>());
    });

    test('only the newest held events are kept', () async {
      final platform = MobilePushPlatform();
      const total = MobilePushPlatform.heldEventLimit + 5;
      for (var index = 0; index < total; index++) {
        platform.onTap(
          PlatformPushTap(scope: 'owui:$index', payloadJson: '{}'),
        );
      }
      final events = <PushPlatformEvent>[];
      final subscription = platform.events.listen(events.add);
      await pumpEventQueue();
      await subscription.cancel();

      expect(events, hasLength(MobilePushPlatform.heldEventLimit));
      expect((events.first as PushTapEvent).tap.scope, 'owui:5');
      expect((events.last as PushTapEvent).tap.scope, 'owui:${total - 1}');
    });
  });
}

/// Holds the write of the chosen language until [release].
final class _HeldLocaleStorage extends Fake
    implements OptimizedStorageService {
  Completer<void> _write = Completer<void>();

  void release() {
    _write.complete();
    _write = Completer<void>();
  }

  @override
  String? getLocaleCode() =>
      PreferencesStore.getString(PreferenceKeys.localeCode);

  @override
  Future<void> setLocaleCode(String? code) => _write.future;
}

Future<void> pumpEventQueue() =>
    Future<void>.delayed(Duration.zero)
        .then((_) => Future<void>.delayed(Duration.zero));
