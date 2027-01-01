import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/navigation/providers/drawer_section_notifiers.dart';
import 'package:conduit_core/features/push/services/push_plugin_auto_update.dart';
import 'package:conduit_core/features/web_search/models/web_search_preferences.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_ddgs/conduit_ddgs.dart' show SafeSearch;
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

typedef _Set = Future<void> Function(AppSettingsNotifier settings);

/// Each setter of the settings, with a value other than the default.
final _settings = <String, _Set>{
  'reduceMotion': (s) => s.setReduceMotion(true),
  'animationSpeed': (s) => s.setAnimationSpeed(1.5),
  'hapticsWhileStreaming': (s) => s.setDisableHapticsWhileStreaming(true),
  'citationShowTitles': (s) => s.setCitationShowTitles(true),
  'citationBackground': (s) => s.setCitationBackground(false),
  'notifications': (s) => s.setNotificationsEnabled(true),
  'notificationSound': (s) => s.setNotificationSound(false),
  'notificationSoundAlways': (s) => s.setNotificationSoundAlways(true),
  'notificationInAppBanner': (s) => s.setNotificationInAppBanner(false),
  'notificationSystem': (s) => s.setNotificationSystem(false),
  'notificationChat': (s) => s.setNotificationChatEnabled(false),
  'notificationChannel': (s) => s.setNotificationChannelEnabled(false),
  'notificationScheduled': (s) => s.setNotificationScheduledEnabled(false),
  'notificationWaiting': (s) => s.setNotificationWaitingEnabled(false),
  'notificationOpenWebUiScheduled': (s) =>
      s.setNotificationOpenWebUiScheduledEnabled(true),
  'notificationMentionsOnly': (s) => s.setNotificationChannelMentionsOnly(true),
  'notificationCalendar': (s) => s.setNotificationCalendarEnabled(false),
  'computer': (s) => s.setComputerEnabled(false),
  'composerNotesButton': (s) => s.setShowComposerNotesButton(false),
  'modelNameInComposer': (s) => s.setShowModelNameInComposer(true),
  'hermesScheduledSessions': (s) => s.setHermesShowScheduledSessions(false),
  'hermesGroupByProject': (s) => s.setHermesGroupByProject(true),
  'highContrast': (s) => s.setHighContrast(true),
  'slidingSidebar': (s) => s.setSlidingSidebarEnabled(true),
  'darkMode': (s) => s.setDarkMode(false),
  'defaultModel': (s) => s.setDefaultModel('fern'),
  'openRouterImageModel': (s) => s.setOpenRouterImageGenerationModel('fern'),
  'voiceLocale': (s) => s.setVoiceLocaleId('de-DE'),
  'voiceHoldToTalk': (s) => s.setVoiceHoldToTalk(true),
  'assistantCallEnds': (s) => s.setAssistantCallEndsAfterAnswer(true),
  'voiceAutoSend': (s) => s.setVoiceAutoSendFinal(true),
  'socketTransport': (s) => s.setSocketTransportMode('polling'),
  'messageActions': (s) => s.setInlineMessageActions(['copy']),
  'quickPills': (s) => s.setQuickPills(['web']),
  'chatWebSearch': (s) => s.setChatWebSearchEnabled(true),
  'chatImages': (s) => s.setChatImageGenerationEnabled(true),
  'webSearchEngine': (s) => s.setWebSearchEngine(WebSearchEngineChoice.brave),
  'webSearchSafeSearch': (s) => s.setWebSearchSafeSearch(SafeSearch.off),
  'webSearchRegion': (s) => s.setWebSearchRegion('de-de'),
  'directVoiceProvider': (s) => s.setDirectVoiceProvider(
    const DirectVoiceProviderSettings(profileId: 'orchard'),
  ),
  'sendOnEnter': (s) => s.setSendOnEnter(true),
  'temporaryChat': (s) => s.setTemporaryChatByDefault(true),
  'advancedFeatures': (s) => s.setAdvancedFeaturesEnabled(true),
  'pinnedModels': (s) => s.setPinnedModels(['fern']),
  'a pinned model': (s) => s.togglePinnedModel('fern'),
  'sttPreference': (s) => s.setSttPreference(SttPreference.serverOnly),
  'voiceCallMode': (s) => s.setVoiceCallMode(VoiceCallMode.standard),
  'voiceBargeIn': (s) => s.setVoiceBargeInEnabled(true),
  'sttLanguage': (s) => s.setSttLanguageCode('de'),
  'ttsVoice': (s) => s.setTtsVoice('wren'),
  'ttsVoiceName': (s) => s.setTtsVoiceName('Wren'),
  'ttsDeviceVoice': (s) => s.setTtsDeviceVoiceSelection('wren', 'Wren'),
  'ttsSpeed': (s) => s.setTtsSpeed(1.5),
  'ttsPitch': (s) => s.setTtsPitch(1.5),
  'ttsVolume': (s) => s.setTtsVolume(0.5),
  'ttsEngine': (s) => s.setTtsEngine(TtsEngine.server),
  'ttsEngineSelection': (s) => s.setTtsEngineSelection(TtsEngine.server),
  'ttsServerVoiceName': (s) => s.setTtsServerVoiceName('Wren'),
  'ttsServerVoiceId': (s) => s.setTtsServerVoiceId('wren'),
  'ttsServerVoice': (s) => s.setTtsServerVoiceSelection('wren', 'Wren'),
  'voiceSilence': (s) => s.setVoiceSilenceDuration(900),
  'androidAssistant': (s) =>
      s.setAndroidAssistantTrigger(AndroidAssistantTrigger.newChat),
};

/// The choices that stand beside them: what shows one, and what sets it.
final _others =
    <String, (ProviderListenable<Object?>, Future<void> Function(_Read))>{
      'direct history': (
        directHistoryPolicyProvider,
        (read) => read(directHistoryPolicyProvider.notifier)
            .setPolicy(DirectHistoryPolicy.localOnly),
      ),
      'device notifications': (
        appSettingsProvider.select(
          (_) => PreferencesStore.getBool(PreferenceKeys.notificationsEnabled),
        ),
        (read) => read(appSettingsProvider.notifier)
            .setDeviceNotificationsEnabled(true),
      ),
      'direct images': (
        directMaxImagesPerRequestProvider,
        (read) => read(directMaxImagesPerRequestProvider.notifier).set(3),
      ),
      'apple pcc': (
        applePccEnabledProvider,
        (read) => read(applePccEnabledProvider.notifier).setEnabled(false),
      ),
      'effort': (
        localReasoningEffortsProvider,
        (read) =>
            read(localReasoningEffortsProvider.notifier).set('fern', 'high'),
      ),
      'sidebar section': (
        showPinnedProvider,
        (read) => read(showPinnedProvider.notifier).set(false),
      ),
    };

typedef _Read = T Function<T>(ProviderListenable<T> provider);

/// A device that refuses to store: it says so, and reads back the value all the
/// same until the app is closed.
final class _Device extends InMemoryKeyValueStore {
  bool refuses = false;

  /// The one setting it refuses, whatever becomes of the others.
  String? refused;

  /// The setting it takes its time for, and until when.
  (String, Completer<void>)? slow;

  Future<bool> _answer(String key, Future<bool> stored) async {
    final no = refuses || key == refused;
    if (slow case (final held, final until) when key == held) {
      await until.future;
    }
    return await stored && !no;
  }

  @override
  Future<bool> setBool(String key, bool value) =>
      _answer(key, super.setBool(key, value));
  @override
  Future<bool> setInt(String key, int value) =>
      _answer(key, super.setInt(key, value));
  @override
  Future<bool> setDouble(String key, double value) =>
      _answer(key, super.setDouble(key, value));
  @override
  Future<bool> setString(String key, String value) =>
      _answer(key, super.setString(key, value));
  @override
  Future<bool> setStringList(String key, List<String> value) =>
      _answer(key, super.setStringList(key, value));
  @override
  Future<bool> remove(String key) => _answer(key, super.remove(key));
}

void main() {
  late _Device device;
  late ProviderContainer container;

  setUp(() {
    PreferencesStore.debugOverride(device = _Device());
    addTearDown(PreferencesStore.debugReset);
    container = ProviderContainer();
    addTearDown(container.dispose);
  });

  test('each setter there is stands in the table', () {
    Set<String> named(String path, RegExp what) => {
      for (final match in what.allMatches(File(path).readAsStringSync()))
        match[1]!,
    };
    final there = {
      for (final part in ['', '_account_notifications'])
        ...named(
          'lib/services/settings_service$part.dart',
          RegExp(r'^  Future<\w+> ((?:set|toggle)\w+)\(', multiLine: true),
        ),
    };
    final tried = named(
      'test/services/refused_settings_writes_test.dart',
      RegExp(r'\.((?:set|toggle)\w+)\('),
    );
    check(there.length).isGreaterThan(50);
    // Saves through setInlineMessageActions.
    tried.add('setMessageActionVisible');
    check(there.difference(tried)).isEmpty();
  });

  for (final MapEntry(key: name, value: set) in _settings.entries) {
    test('$name: refused by the device, the last one shows and counts', () async {
      AppSettings shown() => container.read(appSettingsProvider);
      final settings = container.read(appSettingsProvider.notifier);
      final before = shown();
      device.refuses = true;
      await check(set(settings)).throws<StateError>();
      check(shown()).equals(before);
      check(await SettingsService.loadSettings()).equals(before);

      device.refuses = false;
      await set(settings);
      check(shown()).not((it) => it.equals(before));
      check(await SettingsService.loadSettings()).equals(shown());
    });
  }

  for (final MapEntry(key: name, value: (shows, set)) in _others.entries) {
    test('$name: refused by the device, the last one shows and counts', () async {
      final before = '${container.read(shows)}';
      device.refuses = true;
      await check(set(container.read)).throws<StateError>();
      check('${container.read(shows)}').equals(before);
      final next = ProviderContainer();
      addTearDown(next.dispose);
      check('${next.read(shows)}').equals(before);

      device.refuses = false;
      await set(container.read);
      check('${container.read(shows)}').not((it) => it.equals(before));
    });
  }

  test('two refused at once leave what was stored before both', () async {
    await PreferencesStore.put('speed', 1);
    device.refuses = true;
    final first = PreferencesStore.putOrKeep('speed', 2);
    final second = PreferencesStore.putOrKeep('speed', 3);
    await check(first).throws<StateError>();
    await check(second).throws<StateError>();
    check(PreferencesStore.getInt('speed')).equals(1);
  });

  test('one refused before one that is stored doesn\'t take that back', () async {
    device.refuses = true;
    final first = PreferencesStore.putOrKeep('speed', 2);
    final refused = check(first).throws<StateError>();
    await null;
    device.refuses = false;
    await PreferencesStore.putOrKeep('speed', 3);
    await refused;
    check(PreferencesStore.getInt('speed')).equals(3);
  });

  test('one that is refused takes back none still on its way', () async {
    AppSettings shown() => container.read(appSettingsProvider);
    final settings = container.read(appSettingsProvider.notifier);
    final held = Completer<void>();
    device
      ..slow = (PreferenceKeys.reduceMotion, held)
      ..refused = PreferenceKeys.highContrast;
    // Saves every setting, one after the other, and is at the first.
    final speed = settings.setTtsSpeed(2);
    await pumpEventQueue();
    await check(settings.setHighContrast(true)).throws<StateError>();
    check(shown()).equals(const AppSettings(ttsSpeed: 2));
    device.refused = null;
    held.complete();
    await speed;
    check(shown()).equals(const AppSettings(ttsSpeed: 2));
    check(await SettingsService.loadSettings()).equals(shown());
  });

  test('one that is refused, and stored with all the others since, shows as it '
      'is stored', () async {
    AppSettings shown() => container.read(appSettingsProvider);
    final settings = container.read(appSettingsProvider.notifier);
    final held = Completer<void>();
    device
      ..slow = (PreferenceKeys.highContrast, held)
      ..refused = PreferenceKeys.highContrast;
    final refused = settings.setHighContrast(true);
    device
      ..slow = null
      ..refused = null;
    // Saves every setting, as it is shown.
    final speed = settings.setTtsSpeed(2);
    held.complete();
    await check(refused).throws<StateError>();
    await speed;
    check(shown().ttsSpeed).equals(2);
    check(shown()).equals(await SettingsService.loadSettings());
  });

  test('the push plugins are updated only on a yes that is stored', () async {
    bool automatic() => container.read(pushPluginUpdatesProvider).automatic;
    final updates = container.read(pushPluginUpdatesProvider.notifier);
    await updates.setAutomatic(false);
    device.refuses = true;
    final asked = updates.setAutomatic(true);
    check(automatic()).isFalse();
    await check(asked).throws<StateError>();
    check(automatic()).isFalse();

    device.refuses = false;
    await updates.setAutomatic(true);
    check(automatic()).isTrue();
    // A no holds at once; where it can't be kept, the switch says so.
    device.refuses = true;
    final no = updates.setAutomatic(false);
    check(automatic()).isFalse();
    await check(no).throws<StateError>();
    check(automatic()).isTrue();
  });

  test('a pin that is refused without an account is shown no more', () async {
    final pinning = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        activeServerProvider.overrideWith((ref) => null),
      ],
    );
    addTearDown(pinning.dispose);
    final pins = pinning.read(personalizationSettingsProvider.notifier);
    await pins.togglePinnedModel('oak');
    device.refuses = true;
    await check(pins.togglePinnedModel('elm')).throws<StateError>();
    check(pinning.read(effectivePinnedModelIdsProvider)).deepEquals(['oak']);
    check(pinning.read(personalizationSettingsProvider).value!.pinnedModelIds)
        .deepEquals(['oak']);
  });
}
