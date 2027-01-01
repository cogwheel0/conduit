import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/core/providers/app_startup_providers.dart';
import 'package:conduit/core/router/app_router.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/core/services/native_sheet_hydration_service.dart';
import 'package:conduit/core/utils/native_sheet_utils.dart';
import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/services/text_to_speech_service.dart';
import 'package:conduit/main.dart';
import 'package:conduit/platform/flutter_key_value_store.dart';
import 'package:conduit/platform/quick_actions_service.dart';
import 'package:conduit/platform/conduit_platform_apis.g.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatWakelockCoordinatorProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart'
    show endVoiceCallsProvider;
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show fullSignOutReplyGuardProvider;
import 'package:conduit_core/providers/openwebui_route_resolver.dart';
import 'package:conduit_core/services/optimized_storage_service.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart' show Scaffold;
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../../support/attached_router.dart';

class _MockOptimizedStorageService extends Mock
    implements OptimizedStorageService {}

class _NoModels extends Models {
  @override
  Future<List<Model>> build() async => const <Model>[];
}

class _IdleStartup extends AppStartupFlow {
  @override
  FutureOr<void> build() {}

  @override
  void start() {}
}

class _IdleQuickActions extends QuickActionsCoordinator {
  @override
  FutureOr<void> build() {}
}

/// Checks no server addresses: the mocked storage keeps no servers, and a
/// check failing to read them would wait to run again past the test.
class _IdleRoutes extends OpenWebUiRouteResolver {
  @override
  OpenWebUiRouteStatus build() => const OpenWebUiRouteStatus();
}

final _applyDetailPatchChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.applyDetailPatch',
  NativeSheetHostApi.pigeonChannelCodec,
);

final _dismissChannel = BasicMessageChannel<Object?>(
  'dev.flutter.pigeon.conduit.NativeSheetHostApi.dismiss',
  NativeSheetHostApi.pigeonChannelCodec,
);

final AppLocalizations _l10nEn = lookupAppLocalizations(const Locale('en'));

const _ada = User(
  id: 'user-1',
  username: 'ada',
  email: 'ada@example.com',
  role: 'user',
);

/// Its platform voices would never answer here.
class _NoVoices extends Fake implements TextToSpeechService {
  Completer<void>? loading;

  @override
  bool get deviceEngineAvailable => true;

  @override
  Future<void> updateSettings({
    Object? voice,
    double? speed,
    double? pitch,
    double? volume,
    TtsEngine? engine,
    Object? serverVoice,
  }) async => await loading?.future;

  @override
  Future<List<Map<String, dynamic>>> getAvailableVoices() async => const [];
}

class _InCall extends Notifier<bool> {
  @override
  bool build() => false;

  void become(bool on) => state = on;
}

final _inCall = NotifierProvider<_InCall, bool>(_InCall.new);

class _Preview extends TextToSpeechController {
  int asked = 0;

  @override
  TextToSpeechState build() => const TextToSpeechState();

  @override
  Future<void> toggleForMessage({
    required String messageId,
    required String text,
    ({String? voice})? sample,
  }) async => asked++;
}

class _ShownAutoSend extends Notifier<AutoSendSwitch> {
  @override
  AutoSendSwitch build() => (on: null, account: true);

  void become(AutoSendSwitch next) => state = next;
}

final _shownAutoSend = NotifierProvider<_ShownAutoSend, AutoSendSwitch>(
  _ShownAutoSend.new,
);

class _ReadFinished extends ReadFinishedAnswers {
  @override
  bool build() => false;

  @override
  Future<void> set(bool on, {required bool account}) async {
    if (!account) state = on;
  }
}

class _AutoSend extends DictationAutoSend {
  bool refuses = false;
  final set_ = <(bool, bool)>[];
  Completer<void>? saving;

  @override
  Future<void> set(bool on, {required bool account}) async {
    await saving?.future;
    if (refuses) throw StateError('refused');
    set_.add((on, account));
    ref.read(_shownAutoSend.notifier).become((on: on, account: account));
  }
}

class _SignedInUser extends Notifier<User?> {
  @override
  User? build() => null;

  void signIn(User? user) => state = user;
}

final _signedInUser = NotifierProvider<_SignedInUser, User?>(_SignedInUser.new);

/// Records every detail patch the app sends to the native sheet.
List<PlatformNativeSheetApplyDetailPatchRequest> _recordPatches() {
  final patches = <PlatformNativeSheetApplyDetailPatchRequest>[];
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, (
        message,
      ) async {
        patches.add(
          (message! as List<Object?>).single!
              as PlatformNativeSheetApplyDetailPatchRequest,
        );
        return <Object?>[true];
      });
  return patches;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    SharedPreferences.setMockInitialValues(<String, Object>{});
    PreferencesStore.debugOverride(await FlutterKeyValueStore.load());
    NativeSheetBridge.instance.debugIsIOSOverride = true;
  });

  tearDown(() {
    PreferencesStore.debugReset();
    NativeSheetBridge.instance.debugIsIOSOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockDecodedMessageHandler<Object?>(_applyDetailPatchChannel, null)
      ..setMockDecodedMessageHandler<Object?>(_dismissChannel, null);
  });

  /// Boots [ConduitApp] with the platform seams idle, so a native sheet event
  /// can be delivered through the real bridge and its effect observed.
  Future<ProviderContainer> pumpApp(
    WidgetTester tester, {
    List<GoRoute> routes = const <GoRoute>[],
    List<Override> overrides = const <Override>[],
  }) async {
    final storage = _MockOptimizedStorageService();
    when(storage.getThemeMode).thenReturn(null);
    when(storage.getThemePaletteId).thenReturn(null);
    when(storage.getLocaleCode).thenReturn(null);
    when(storage.getReviewerMode).thenAnswer((_) async => false);
    final router = GoRouter(
      navigatorKey: NavigationService.navigatorKey,
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Scaffold(body: SizedBox.shrink()),
        ),
        ...routes,
      ],
    );
    // The real router provider attaches itself; the override must do the same,
    // or a native action has nothing to navigate.
    attachRouterForTest(router);
    addTearDown(router.dispose);
    final container = ProviderContainer(
      overrides: [
        optimizedStorageServiceProvider.overrideWithValue(storage),
        modelsProvider.overrideWith(_NoModels.new),
        appStartupFlowProvider.overrideWith(_IdleStartup.new),
        quickActionsCoordinatorProvider.overrideWith(_IdleQuickActions.new),
        openWebUiRouteResolverProvider.overrideWith(_IdleRoutes.new),
        userScopedProviderCleanupProvider.overrideWithValue(null),
        chatWakelockCoordinatorProvider.overrideWithValue(null),
        goRouterProvider.overrideWithValue(router),
        ...overrides,
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const ConduitApp(),
      ),
    );
    await tester.pump();
    return container;
  }

  /// Puts page [id] on screen, as the sheet says it does when it shows it:
  /// its rows act only once it has been described.
  Future<void> openPage(
    WidgetTester tester,
    ProviderContainer container,
    String id,
  ) async {
    NativeSheetBridge.instance.onDetailAppeared(
      PlatformNativeSheetDetailAppearedEvent(detailId: id),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('native automatic actions persist and reject stale reordering', (
    tester,
  ) async {
    final patches = _recordPatches();
    final container = await pumpApp(tester);
    await openPage(tester, container, 'message-actions');
    patches.clear();
    for (final automatic in [false, true]) {
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'message-actions-automatic',
          value: automatic,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        container.read(appSettingsProvider).inlineMessageActions,
        automatic ? isNull : defaultInlineMessageActions,
      );
      expect(
        (await SettingsService.loadSettings()).inlineMessageActions,
        automatic ? isNull : defaultInlineMessageActions,
      );
    }
    expect(
      patches.where((patch) => patch.detailId == 'message-actions'),
      hasLength(2),
    );
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'message-actions-reorder',
        value: [
          'message-action:tts',
          'message-action:copy',
          'message-action:regenerate',
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(appSettingsProvider).inlineMessageActions, isNull);
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'message-action:share',
        value: true,
      ),
    );
    await tester.pumpAndSettle();
    expect(container.read(appSettingsProvider).inlineMessageActions, isNull);
  });

  testWidgets(
    'native message action reordering saves and rejects stale choices',
    (tester) async {
      final patches = _recordPatches();
      final container = await pumpApp(tester);
      await container
          .read(appSettingsProvider.notifier)
          .setInlineMessageActions(defaultInlineMessageActions);
      await openPage(tester, container, 'message-actions');
      patches.clear();
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'message-actions-reorder',
          value: [
            'message-action:regenerate',
            'message-action:copy',
            'message-action:tts',
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(container.read(appSettingsProvider).inlineMessageActions, [
        'regenerate',
        'copy',
        'tts',
      ]);
      expect((await SettingsService.loadSettings()).inlineMessageActions, [
        'regenerate',
        'copy',
        'tts',
      ]);
      // UIKit has already moved the row: the page the core answers with is
      // the one on screen, and is not sent again mid-move.
      expect(
        patches.where((patch) => patch.detailId == 'message-actions'),
        isEmpty,
      );
      for (final invalid in [
        ['message-action:share', 'message-action:copy', 'message-action:tts'],
        ['message-action:copy', 'message-action:copy', 'message-action:tts'],
        ['message-action:copy'],
        [
          'message-action:regenerate',
          'message-action:copy',
          'message-action:tts',
          1,
        ],
      ]) {
        NativeSheetBridge.instance.onControlChanged(
          PlatformNativeSheetControlChangedEvent(
            id: 'message-actions-reorder',
            value: invalid,
          ),
        );
        await tester.pumpAndSettle();
        expect(container.read(appSettingsProvider).inlineMessageActions, [
          'regenerate',
          'copy',
          'tts',
        ]);
      }
    },
  );

  testWidgets('Auto-Send on Voice follows the switch that counts, and a tap '
      'saves the one that was shown', (tester) async {
    final patches = _recordPatches();
    final autoSend = _AutoSend();
    final container = await pumpApp(
      tester,
      overrides: [
        dictationAutoSendProvider.overrideWith(() => autoSend),
        dictationAutoSendSwitchProvider.overrideWith(
          (ref) => ref.watch(_shownAutoSend),
        ),
        textToSpeechServiceProvider.overrideWithValue(_NoVoices()),
      ],
    );
    (String, Object?, bool) row() {
      final item = patches
          .lastWhere((patch) => patch.detailId == 'voice')
          .sections
          .expand((section) => section.items)
          .singleWhere((item) => item.id.startsWith('stt-auto-send'));
      return (item.id, item.value, item.disabled ?? false);
    }

    Future<void> become(AutoSendSwitch next) async {
      patches.clear();
      container.read(_shownAutoSend.notifier).become(next);
      await tester.pumpAndSettle();
    }

    Future<void> tap(bool on) async {
      final (id, _, _) = row();
      patches.clear();
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(id: id, value: on),
      );
      await tester.pumpAndSettle();
    }

    await openPage(tester, container, 'voice');
    check(row()).equals((nativeAccountAutoSendId, false, true));
    // The account's answer comes late.
    await become((on: true, account: true));
    check(row()).equals((nativeAccountAutoSendId, true, false));
    await tap(false);
    check(row()).equals((nativeAccountAutoSendId, false, false));
    // The new chat's model turns out to be a connection of this device.
    await become((on: false, account: false));
    check(row()).equals((nativeDeviceAutoSendId, false, false));
    await tap(true);
    check(autoSend.set_).deepEquals([(false, true), (true, false)]);

    autoSend.refuses = true;
    await tap(false);
    check(row()).equals((nativeDeviceAutoSendId, true, false));

    // Another page is on screen: Voice is not drawn any more.
    await openPage(tester, container, 'message-actions');
    await become((on: true, account: true));
    check(patches.where((patch) => patch.detailId == 'voice')).isEmpty();
  });

  testWidgets('Preview Voice is off while a call has the speech', (
    tester,
  ) async {
    final patches = _recordPatches();
    final speech = _Preview();
    final container = await pumpApp(
      tester,
      overrides: [
        voiceSamplesAllowedProvider.overrideWith((ref) => !ref.watch(_inCall)),
        textToSpeechControllerProvider.overrideWith(() => speech),
        textToSpeechServiceProvider.overrideWithValue(_NoVoices()),
      ],
    );
    bool disabled() => patches
        .lastWhere((patch) => patch.detailId == 'voice')
        .sections
        .expand((section) => section.items)
        .singleWhere((item) => item.id == 'tts-preview')
            .disabled ??
        false;
    Future<void> tap() async {
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(id: 'tts-preview', value: 'Hi'),
      );
      await tester.pumpAndSettle();
    }

    await openPage(tester, container, 'voice');
    check(disabled()).isFalse();
    container.read(_inCall.notifier).become(true);
    await tester.pumpAndSettle();
    check(disabled()).isTrue();
    // Tapped before the row was drawn again.
    await tap();
    check(speech.asked).equals(0);

    container.read(_inCall.notifier).become(false);
    await tester.pumpAndSettle();
    check(disabled()).isFalse();
    await tap();
    check(speech.asked).equals(1);
  });

  testWidgets('Auto-Playback Response on Voice is stored, and drawn as it is '
      'then', (tester) async {
    final patches = _recordPatches();
    final container = await pumpApp(
      tester,
      overrides: [
        readFinishedAnswersProvider.overrideWith(_ReadFinished.new),
        readFinishedAnswersSwitchProvider.overrideWith(
          (ref) => (on: ref.watch(readFinishedAnswersProvider), account: false),
        ),
        textToSpeechServiceProvider.overrideWithValue(_NoVoices()),
      ],
    );
    bool? shown() =>
        patches
                .lastWhere((patch) => patch.detailId == 'voice')
                .sections
                .expand((section) => section.items)
                .singleWhere((item) => item.id == nativeDeviceReadFinishedId)
                .value
            as bool?;

    await openPage(tester, container, 'voice');
    check(shown()).equals(false);
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: nativeDeviceReadFinishedId,
        value: true,
      ),
    );
    await tester.pumpAndSettle();
    check(shown()).equals(true);
    check(container.read(readFinishedAnswersProvider)).isTrue();
  });

  testWidgets('Voice left while its voices load does not follow Auto-Send', (
    tester,
  ) async {
    final patches = _recordPatches();
    final voices = _NoVoices()..loading = Completer<void>();
    final container = await pumpApp(
      tester,
      overrides: [
        dictationAutoSendSwitchProvider.overrideWith(
          (ref) => ref.watch(_shownAutoSend),
        ),
        textToSpeechServiceProvider.overrideWithValue(voices),
      ],
    );
    await openPage(tester, container, 'voice');
    await openPage(tester, container, 'message-actions');
    voices.loading!.complete();
    await tester.pumpAndSettle();
    patches.clear();

    container.read(_shownAutoSend.notifier).become((on: true, account: true));
    await tester.pumpAndSettle();
    check(patches.where((patch) => patch.detailId == 'voice')).isEmpty();
  });

  testWidgets('Voice stops following Auto-Send as it closes in the app\'s own '
      'settings, though a change is still being saved, and follows it again '
      'once opened', (tester) async {
    final patches = _recordPatches();
    final autoSend = _AutoSend();
    final container = await pumpApp(
      tester,
      overrides: [
        dictationAutoSendProvider.overrideWith(() => autoSend),
        dictationAutoSendSwitchProvider.overrideWith(
          (ref) => ref.watch(_shownAutoSend),
        ),
        textToSpeechServiceProvider.overrideWithValue(_NoVoices()),
      ],
    );
    Future<int> drawnFor(AutoSendSwitch next) async {
      patches.clear();
      container.read(_shownAutoSend.notifier).become(next);
      await tester.pumpAndSettle();
      return patches.where((patch) => patch.detailId == 'voice').length;
    }

    void close() =>
        container.read(nativeSheetHydrationServiceProvider).stopFollowing(
          'voice',
        );

    await openPage(tester, container, 'voice');
    check(await drawnFor((on: true, account: true))).isGreaterThan(0);
    close();
    check(await drawnFor((on: false, account: true))).equals(0);

    await openPage(tester, container, 'voice');
    check(await drawnFor((on: true, account: true))).isGreaterThan(0);
    final saving = autoSend.saving = Completer<void>();
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: nativeAccountAutoSendId,
        value: false,
      ),
    );
    await tester.pump();
    close();
    saving.complete();
    await tester.pumpAndSettle();
    check(autoSend.set_).isNotEmpty();
    check(await drawnFor((on: true, account: false))).equals(0);
  });

  testWidgets('Voice draws a setting changed while its voices loaded as it is '
      'then', (tester) async {
    final patches = _recordPatches();
    final voices = _NoVoices()..loading = Completer<void>();
    final container = await pumpApp(
      tester,
      overrides: [textToSpeechServiceProvider.overrideWithValue(voices)],
    );
    final before = container.read(appSettingsProvider).voiceBargeInEnabled;
    await openPage(tester, container, 'voice');
    await container
        .read(appSettingsProvider.notifier)
        .setVoiceBargeInEnabled(!before);
    voices.loading!.complete();
    await tester.pumpAndSettle();

    final row = patches
        .lastWhere((patch) => patch.detailId == 'voice')
        .sections
        .expand((section) => section.items)
        .singleWhere((item) => item.id == 'voice-barge-in');
    check(row.value).equals(!before);
  });

  testWidgets('Voice\'s switches each save their own setting', (tester) async {
    final voices = _NoVoices()..loading = (Completer<void>()..complete());
    final container = await pumpApp(
      tester,
      overrides: [textToSpeechServiceProvider.overrideWithValue(voices)],
    );
    await openPage(tester, container, 'voice');
    (bool, bool, bool) saved() {
      final settings = container.read(appSettingsProvider);
      return (
        settings.voiceBargeInEnabled,
        settings.voiceHoldToTalk,
        settings.assistantCallEndsAfterAnswer,
      );
    }

    final (bargeIn, holds, ends) = saved();
    check((holds, ends)).equals((false, false));
    for (final (id, value, expected) in [
      ('voice-hold-to-talk', true, (bargeIn, true, false)),
      ('voice-barge-in', !bargeIn, (!bargeIn, true, false)),
      ('assistant-call-ends-after-answer', true, (!bargeIn, true, true)),
    ]) {
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(id: id, value: value),
      );
      await tester.pumpAndSettle();
      check(saved()).equals(expected);
    }
  });

  testWidgets('the native Advanced toggle saves its boolean, and Chats, '
      'showing it already, is not sent again', (tester) async {
    final patches = _recordPatches();
    final container = await pumpApp(tester);
    await openPage(tester, container, 'chats');
    patches.clear();
    bool saved() => container.read(appSettingsProvider).advancedFeaturesEnabled;
    check(saved()).isFalse();

    // A non-boolean payload from the platform is ignored.
    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'advanced-features',
        value: 'true',
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isFalse();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'advanced-features',
        value: true,
      ),
    );
    await tester.pumpAndSettle();

    check(saved()).isTrue();
    check(PreferencesStore.getBool(PreferenceKeys.advancedFeaturesEnabled))
        .equals(true);
    check(patches.where((p) => p.detailId == 'chats')).isEmpty();
  });

  group('the open Settings root', () {
    List<String> rootRows(PlatformNativeSheetApplyDetailPatchRequest patch) => [
      for (final section in patch.sections) ...section.items.map((i) => i.id),
    ];

    testWidgets('gains and loses the Advanced group as Advanced is toggled', (
      tester,
    ) async {
      final patches = _recordPatches();
      final container = await pumpApp(
        tester,
        overrides: [
          // Personal connections follow Advanced, as they do for an account
          // the server lets keep them.
          personalConnectionsEntryVisibleProvider.overrideWith(
            (ref) => ref.watch(
              appSettingsProvider.select((s) => s.advancedFeaturesEnabled),
            ),
          ),
        ],
      );
      container
          .read(nativeSheetHydrationServiceProvider)
          .rememberProfileRoot(null);
      await openPage(tester, container, 'chats');

      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'advanced-features',
          value: true,
        ),
      );
      await tester.pumpAndSettle();

      final on = patches.lastWhere((p) => p.detailId == 'profile-menu');
      check(on.title).equals('Settings');
      // The group has no heading, like every root group; its footer says
      // why it is there.
      final advanced = on.sections.singleWhere(
        (s) => s.footer == 'Shown because Advanced is turned on in Chats.',
      );
      check(advanced.title).isNull();
      check(advanced.items.map((i) => i.id))
          .deepEquals([NativeSheetRoutes.personalConnections]);

      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'advanced-features',
          value: false,
        ),
      );
      await tester.pumpAndSettle();

      final off = patches.lastWhere((p) => p.detailId == 'profile-menu');
      check(off.sections.map((s) => s.footer)).not(
        (it) => it.contains('Shown because Advanced is turned on in Chats.'),
      );
      check(rootRows(off))
          .not((it) => it.contains(NativeSheetRoutes.personalConnections));
      // The page of the row it just lost, still open, says why it is closed.
      NativeSheetBridge.instance.onDetailAppeared(
        PlatformNativeSheetDetailAppearedEvent(
          detailId: NativeSheetRoutes.personalConnections,
        ),
      );
      await tester.pumpAndSettle();
      final page = patches.lastWhere(
        (p) => p.detailId == NativeSheetRoutes.personalConnections,
      );
      check(page.items.map((item) => item.title)).deepEquals([
        _l10nEn.advancedRequiredMessage(_l10nEn.personalConnectionsTitle),
      ]);
    });

    testWidgets('is not rebuilt once another account signed in', (
      tester,
    ) async {
      final patches = _recordPatches();
      final container = await pumpApp(
        tester,
        overrides: [
          currentUserProvider2.overrideWith((ref) => ref.watch(_signedInUser)),
        ],
      );
      container.read(_signedInUser.notifier).signIn(_ada);
      final service = container.read(nativeSheetHydrationServiceProvider);
      service.rememberProfileRoot(
        const NativeProfileRootAccount(
          displayName: 'Ada',
          email: 'ada@example.com',
        ),
      );

      check(await service.refreshProfileRoot()).isTrue();
      final rebuilt = patches.lastWhere((p) => p.detailId == 'profile-menu');
      // Still Ada's: her card first, opening her profile, her own rows
      // after it.
      final card = rebuilt.sections.first.items.first;
      check(card.id).equals(NativeSheetRoutes.profile);
      check(card.title).equals('Ada');
      check(rootRows(rebuilt)).contains(NativeSheetRoutes.notificationSettings);

      patches.clear();
      container
          .read(_signedInUser.notifier)
          .signIn(_ada.copyWith(id: 'user-2', email: 'grace@example.com'));
      check(await service.refreshProfileRoot()).isFalse();
      check(patches).isEmpty();
    });

    testWidgets('nothing is sent when no Settings root is on record', (
      tester,
    ) async {
      final patches = _recordPatches();
      final container = await pumpApp(tester);

      check(
        await container
            .read(nativeSheetHydrationServiceProvider)
            .refreshProfileRoot(),
      ).isFalse();
      check(patches.where((p) => p.detailId == 'profile-menu')).isEmpty();
    });
  });

  testWidgets('the native sidebar toggle saves only boolean values', (
    tester,
  ) async {
    final container = await pumpApp(tester);
    expect(container.read(appSettingsProvider).slidingSidebarEnabled, isFalse);
    // A value that is not a boolean leaves the setting as it was, whichever
    // way it was set.
    for (final (value, expected) in [
      ('yes', false),
      (true, true),
      ('no', true),
      (false, false),
    ]) {
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: 'sliding-sidebar',
          value: value,
        ),
      );
      await tester.pumpAndSettle();
      expect(
        container.read(appSettingsProvider).slidingSidebarEnabled,
        expected,
      );
    }
  });

  testWidgets('the native citation titles toggle saves its boolean', (
    tester,
  ) async {
    _recordPatches();
    final container = await pumpApp(tester);
    await openPage(tester, container, 'chats');
    bool saved() => container.read(appSettingsProvider).citationShowTitles;
    check(saved()).isFalse();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'citation-show-titles',
        value: 'yes',
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isFalse();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'citation-show-titles',
        value: true,
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isTrue();
  });

  testWidgets('the native Computer toggle saves only booleans', (tester) async {
    _recordPatches();
    final container = await pumpApp(tester);
    await openPage(tester, container, 'chats');
    bool saved() => container.read(appSettingsProvider).computerEnabled;
    check(saved()).isTrue();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'computer-enabled',
        value: 'false',
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isTrue();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: 'computer-enabled',
        value: false,
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isFalse();
    check((await SettingsService.loadSettings()).computerEnabled).isFalse();
  });

  for (final goesOn in [false, true]) {
    testWidgets('Sign Out while a reply is written asks before anything goes: '
        '${goesOn ? 'Sign Out Anyway' : 'Cancel'}', (tester) async {
      var began = 0;
      await pumpApp(
        tester,
        overrides: [
          fullSignOutReplyGuardProvider.overrideWithValue(() => true),
          // The first thing that a sign-out does.
          endVoiceCallsProvider.overrideWithValue(({over}) {
            began++;
            throw StateError('far enough');
          }),
        ],
      );
      NativeSheetBridge.instance.onControlChanged(
        PlatformNativeSheetControlChangedEvent(
          id: nativeSignOutActionId,
          value: false,
        ),
      );
      await tester.pumpAndSettle();
      check(began).equals(0);
      expect(find.text(_l10nEn.accountsSignOutStopsReply), findsOneWidget);
      await tester.tap(
        find.text(goesOn ? _l10nEn.accountsSignOutAnyway : _l10nEn.cancel),
      );
      await tester.pumpAndSettle();
      check(began).equals(goesOn ? 1 : 0);
    });
  }

  testWidgets('the native citation background toggle saves only booleans', (
    tester,
  ) async {
    final container = await pumpApp(tester);
    bool saved() => container.read(appSettingsProvider).citationBackground;
    check(saved()).isTrue();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: nativeCitationBackgroundId,
        value: 'false',
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isTrue();

    NativeSheetBridge.instance.onControlChanged(
      PlatformNativeSheetControlChangedEvent(
        id: nativeCitationBackgroundId,
        value: false,
      ),
    );
    await tester.pumpAndSettle();
    check(saved()).isFalse();
    check((await SettingsService.loadSettings()).citationBackground).isFalse();
  });
}
