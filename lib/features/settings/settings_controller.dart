import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/auth/auth_state_manager.dart'
    show authStateManagerProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart';
import 'package:conduit_core/features/notifications/providers/notification_permission.dart';
import 'package:conduit_core/features/notifications/services/notification_prefs_sync.dart';
import 'package:conduit_core/features/push/models/push_status.dart'
    show PushAndroidTransport;
import 'package:conduit_core/features/push/models/push_target.dart'
    show OpenWebUiPushTarget;
import 'package:conduit_core/features/push/providers/push_providers.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart'
    show chatRefusalOwnerProvider;
import 'package:conduit_core/providers/demo_mode.dart' show switchDemo;
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show OpenWebUiAccountChangeResult;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:flutter/services.dart' show TextInput;
import 'package:flutter/widgets.dart';

import '../../core/services/native_sheet_bridge.dart';
import '../../core/services/native_sheet_hydration_service.dart';
import '../../core/utils/current_localizations.dart';
import '../../core/utils/native_sheet_utils.dart';
import '../../core/utils/native_unread_account_section.dart';
import '../../core/utils/tts_voice_utils.dart';
import '../../shared/services/navigation_service.dart';
import '../../shared/theme/theme_providers.dart';
import '../../shared/widgets/platform_ui/vocabulary.dart';
import '../../shared/widgets/sign_out_options_dialog.dart';
import '../auth/widgets/browser_sign_in_settings_sheet.dart'
    show showServerBrowserSignInSettings;
import '../chat/providers/text_to_speech_provider.dart';
import '../hermes/widgets/hermes_connection_switcher.dart';
import '../notifications/services/calendar_reminder_scheduler.dart';
import '../notifications/services/local_notification_service.dart';
import '../profile/widgets/account_actions.dart';
import '../profile/widgets/stt_language_picker.dart'
    show showDeviceSttLanguagePickerSheet;
import '../push/widgets/push_target_actions.dart'
    show setPushEnabledFromNativeSheet;
import 'account_choices.dart';
import 'memory_pages.dart';
import 'settings_page_module.dart';
import 'pages/core_settings_pages.dart' show CoreSettingsPages;
import 'pages/hermes_settings_pages.dart' show HermesSettingsPages;
import 'pages/push_page_ids.dart' show pushTargetSignInActionId;
import 'pages/server_address_settings_pages.dart'
    show
        serverAddressesAddAccountActionId,
        serverAddressesPageId,
        serverBrowserSignInActionId;
import 'settings_pages.dart';

/// Which Settings an event came from.
enum SettingsEventSource {
  /// The iOS native sheet, which closes itself before an action that opens
  /// a Flutter page, so that page arrives without a transition of its own.
  nativeSheet,

  /// The Flutter Settings pages, which stay under any page opened from them.
  flutter;

  /// How a page push's rows open arrives: from the native sheet as it slides
  /// away, without a second transition; from a Flutter Settings page as any
  /// page does.
  NativeSheetNavigationOrigin? get navigationOrigin => switch (this) {
    nativeSheet => const NativeSheetNavigationOrigin(),
    flutter => null,
  };
}

final settingsControllerProvider = Provider<SettingsController>(
  (_) => SettingsController(),
);

/// What every Settings row does, whichever Settings it is in.
///
/// The native sheet and the Flutter Settings pages draw the same page
/// definitions and send their rows here, so a row behaves the same in both.
/// The controller acts through the app root's [WidgetRef], which lives as
/// long as the app; [attach] hands it over.
class SettingsController {
  WidgetRef? _widgetRef;
  final Map<String, String> _nativeSheetDraftValues = {};

  /// Counts visits to the Change Password page, so a change sent on one
  /// visit doesn't report on the next.
  int _passwordVisit = 0;
  Future<void> _nativeSheetControlQueue = Future<void>.value();

  late final _accountChoices = AccountChoices(
    ref: () => ref,
    owner: _controlOwner,
    sayFailed: _sayFailed,
  );

  late final _memoryPages = MemoryPages(
    ref: () => ref,
    owner: _controlOwner,
    say: (message) => _sayFailed((_) => message),
  );

  /// Hands over the app root's ref. Settings events that arrive before it
  /// are dropped, as there is no app to act in yet.
  ///
  /// Settings pages belong to the account they were described for: when
  /// another account (or none) takes over, they are all forgotten, and a
  /// page still open describes itself again for the new one.
  void attach(WidgetRef ref) {
    _widgetRef = ref;
    // The pages' modules follow providers through their provider's Ref. A
    // provider no one listens to goes inactive after each read -- and every
    // row change reads it -- which pauses those subscriptions, so a module
    // would miss the changes it follows. Listened to here, it stays active.
    ref.listenManual(settingsPageModulesProvider, (_, _) {});
    ref.listenManual(
      currentUserProvider2.select((user) => user?.id),
      (previous, next) => _forgetPages(),
    );
    ref.listenManual(apiServiceProvider, (previous, next) {
      if (!identical(previous, next)) _forgetPages();
    });
  }

  SettingsSurface get _surface => ref.read(settingsSurfaceProvider);

  /// Numbers each row change as it joins the queue.
  int _controlsQueued = 0;
  int? _controlHandled;
  int _controlsSettled = 0;

  /// Whether a row change waits in the queue or is being handled.
  bool get changesUnderWay => _controlsSettled < _controlsQueued;

  /// How many row changes have joined the queue so far. A page recording
  /// this as it appears can tell a change made on an earlier visit, still
  /// waiting its turn, from one made on its own.
  int get controlsQueued => _controlsQueued;

  /// The number of the queued row change being handled now; null when none
  /// is (a change handled straight away, outside the queue).
  int? get controlHandled => _controlHandled;

  /// Whether row change [number] ([controlsQueued] as it was sent) still waits
  /// its turn: no page says yet what became of it, done or refused.
  bool controlWaits(int number) =>
      number > (_controlHandled ?? _controlsSettled);

  /// The account a row change belongs to: the user signed in, on the server
  /// they are signed in to (both null with none).
  (String?, String?) _controlOwner() => (
    ref.read(currentUserProvider2)?.id,
    ref.read(apiServiceProvider)?.serverConfig.id,
  );

  /// The row that asks now or asked last, and who was in charge as it did: it acts only
  /// for the account it was asked for.
  ({String id, Object owner})? _question;

  void _forgetPages() {
    _nativeSheetDraftValues.clear();
    _passwordVisit++;
    _accountChoices.forget();
    _memoryPages.forget();
    ref.read(settingsPagesProvider.notifier).clear();
  }

  /// A Settings page closed: what it held unsaved is forgotten, and its
  /// module hears of it. A page closing as its tree goes passes the
  /// [modules] it read while it was up, as no provider may be read then.
  void pageClosed(String detailId, {List<SettingsPageModule>? modules}) {
    if (detailId == 'password') _startPasswordVisit();
    if (detailId == systemPromptPageId) _accountChoices.promptClosed();
    if (_attached) _memoryPages.left(detailId);
    final List<SettingsPageModule> owners;
    if (modules != null) {
      owners = modules;
    } else if (_attached) {
      owners = ref.read(settingsPageModulesProvider);
    } else {
      owners = const [];
    }
    for (final module in owners) {
      if (module.ownsPage(detailId)) module.pageLeft(detailId);
    }
  }

  bool get _attached => _widgetRef?.context.mounted ?? false;

  WidgetRef get ref => _widgetRef!;

  /// Handles one event from a Settings page: a row changed or tapped, a
  /// page appeared, a profile edit, sign out. [source] says which Settings
  /// sent it -- the native sheet, which closes itself before an action that
  /// opens a page, or the Flutter pages, which stay under the page opened.
  void handle(
    NativeSheetEvent event, {
    SettingsEventSource source = SettingsEventSource.nativeSheet,
  }) {
    if (!_attached) return;
    if (event case NativeSheetControlChanged(:final id)
        when id == _question?.id) {
      final askedOf = _question!.owner;
      _question = null;
      if (askedOf != ref.read(chatRefusalOwnerProvider)) return;
    }
    switch (event) {
      case NativeSheetQuestionShown(:final id):
        _question = (id: id, owner: ref.read(chatRefusalOwnerProvider));
      case NativeSheetLogoutRequested():
        unawaited(_handleNativeSheetLogoutRequested());
      case NativeSheetDetailLeft(:final detailId):
        pageClosed(detailId);
      case NativeSheetDismissed():
        for (final module in ref.read(settingsPageModulesProvider)) {
          module.settingsClosed();
        }
        _nativeSheetDraftValues.clear();
        _passwordVisit++;
        _accountChoices.promptClosed();
        _memoryPages.closed();
        // The sheet forgets every page it was handed as it closes; so does
        // Settings, so the next time it opens, a page hands the sheet again
        // the pages its rows lead to rather than taking them as drawn.
        ref.read(settingsPagesProvider.notifier).clear();
      case NativeSheetControlChanged(
        id: 'sign-out',
        value: final bool keepServerDetails,
      ):
        unawaited(
          _handleNativeSheetLogoutRequested(
            keepServerDetails: keepServerDetails,
          ),
        );
      case NativeSheetControlChanged():
        // A change waits its turn behind the ones before it; by then another
        // account may have taken over, and the change, made on a page of the
        // last one, is dropped rather than sent to the new one.
        final owner = _controlOwner();
        final memoryVisit = _memoryPages.visit;
        final sequence = ++_controlsQueued;
        _accountChoices.asked(sequence, event.id, event.value);
        final corePages = ref
            .read(settingsPageModulesProvider)
            .whereType<CoreSettingsPages>()
            .firstOrNull;
        corePages?.changeQueued(sequence, event.id, event.value);
        // Marked as it is pressed, not once its turn comes.
        final hermesPressed = ref.read(
          hermesConnectionPressedProvider.notifier,
        );
        final hermesPicked = switch (event) {
          NativeSheetControlChanged(
            id: nativeHermesUseActionId,
            value: final String connectionId,
          ) =>
            connectionId,
          _ =>
            ref
                .read(settingsPageModulesProvider)
                .whereType<HermesSettingsPages>()
                .firstOrNull
                ?.connectionPicked(event.id),
        };
        final hermesPress = hermesPicked == null
            ? null
            : hermesPressed.press(hermesPicked);
        _nativeSheetControlQueue = _nativeSheetControlQueue.then((_) async {
          try {
            if (owner != _controlOwner()) return;
            _controlHandled = sequence;
            await _handleNativeSheetControlChanged(
              event,
              source,
              memoryVisit: memoryVisit,
              hermesPress: hermesPress,
            );
          } finally {
            if (hermesPress != null) hermesPressed.over(hermesPress);
            corePages?.changeOver(sequence);
            _controlHandled = null;
            _controlsSettled++;
          }
        });
      case NativeSheetDetailAppeared(:final detailId):
        // A password typed on an earlier visit is not combined with this one.
        if (detailId == 'password') _startPasswordVisit();
        if (detailId == systemPromptPageId && _accountChoices.promptOpened()) {
          return;
        }
        _memoryPages.appeared(detailId);
        final hydration = ref.read(nativeSheetHydrationServiceProvider);
        // The native sheet fills in its own Profile page as it opens.
        if (detailId == NativeSheetRoutes.profile &&
            source == SettingsEventSource.flutter) {
          unawaited(
            hydration.hydrateFlutterProfileDetail(currentAppLocalizations()),
          );
        } else {
          unawaited(hydration.openDetail(detailId));
        }
      case NativeEditProfileCommitted():
        unawaited(_handleNativeEditProfileCommitted(event));
    }
  }

  /// The native Settings rows for accounts and connections. Returns whether
  /// [actionId] was one of them.
  Future<bool> _handleNativeAccountAction(
    String actionId,
    Object? value, {
    HermesConnectionPress? hermesPress,
  }) async {
    final context = NavigationService.context;
    // Sign Out from an account row's menu, on the server's page: the
    // Settings sheet closes first, as the sign-out page's own rows do.
    const signOutOfPrefix = '$nativeAccountSignOutOfActionId:';
    if (actionId.startsWith(signOutOfPrefix)) {
      // Waited for, so the sign-out question is not presented over the
      // sheet as it leaves, where it could be dropped.
      if (!await NativeSheetBridge.instance.dismissSettings()) return true;
      return _handleNativeAccountAction(
        nativeAccountSignOutOfActionId,
        actionId.substring(signOutOfPrefix.length),
      );
    }
    switch (actionId) {
      case nativeAccountSwitchActionId:
        if (context == null || value is! String) return true;
        await switchToSavedAccount(context, ref, value);
        return true;
      case nativeAccountAddActionId:
        if (context == null) return true;
        await showAddAccountSheet(
          context,
          ref,
          kind: value is String
              ? AccountKind.values.asNameMap()[value] ?? AccountKind.openWebUi
              : AccountKind.openWebUi,
        );
        return true;
      case serverAddressesAddAccountActionId:
        if (context == null || value is! String) return true;
        openAddAccount(context, ref, serverId: value);
        return true;
      case serverBrowserSignInActionId:
        if (context == null || value is! String) return true;
        await showServerBrowserSignInSettings(context, ref, serverId: value);
        return true;
      case nativeHermesUseActionId:
        if (context == null || value is! String) return true;
        await useHermesConnection(context, ref, value, press: hermesPress);
        return true;
      case nativeLibreChatUseActionId:
        if (context == null || value is! String) return true;
        await switchToLibreChatAccount(context, ref, value);
        return true;
      case nativeLibreChatSignOutActionId:
        if (context == null || value is! String) return true;
        await signOutOfLibreChatAccountOf(context, value);
        await _refreshSignOutPage();
        return true;
      case nativeLibreChatRemoveUnreadActionId:
        if (context == null || value is! String) return true;
        await removeUnreadLibreChatAccount(context, value);
        return true;
      case nativeAccountSignOutOfActionId:
        if (context == null || value is! String) return true;
        final accounts = await ref.read(openWebUiAccountsProvider.future);
        final entry = accounts.where((entry) => entry.id == value).firstOrNull;
        if (entry == null || !context.mounted) return true;
        await signOutOfSavedAccount(context, ref, entry);
        await _refreshSignOutPage();
        // Its server's page no longer lists it, and goes with its last one.
        await ref
            .read(nativeSheetHydrationServiceProvider)
            .hydrateDetail(serverAddressesPageId(entry.server.id));
        return true;
      case nativeDemoLeaveActionId:
        // Nothing of the demo is kept, so nothing is asked.
        await switchDemo(
          ProviderScope.containerOf(ref.context, listen: false),
          on: false,
        );
        if (context != null && context.mounted) context.go(Routes.chat);
        return true;
      case nativeAccountSignOutActionId:
        if (context == null) return true;
        final accounts = await ref.read(openWebUiAccountsProvider.future);
        final active = accounts.where((entry) => entry.isActive).firstOrNull;
        if (active == null || !context.mounted) return true;
        await signOutOfSavedAccount(context, ref, active);
        return true;
    }
    return false;
  }

  Future<void> _handleNativeSheetLogoutRequested({
    bool? keepServerDetails,
  }) async {
    try {
      var resolvedKeepServerDetails = keepServerDetails;
      if (resolvedKeepServerDetails == null) {
        final navigatorContext = NavigationService.context;
        if (navigatorContext == null) {
          throw StateError('Native sign-out navigator is unavailable.');
        }
        resolvedKeepServerDetails = await showSignOutOptionsDialog(
          navigatorContext,
        );
      } else if (NavigationService.context case final context?) {
        // The page that asked is the sheet's own, or Settings'.
        if (!await maySignOutOfEverything(context)) return;
      }
      if (!_attached || resolvedKeepServerDetails == null) return;
      await ref
          .read(signOutCoordinatorProvider)
          .signOut(keepServerDetails: resolvedKeepServerDetails);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-sign-out-failed',
        scope: 'native/sheet',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _handleNativeEditProfileCommitted(
    NativeEditProfileCommitted event,
  ) async {
    final done = await ref
        .read(nativeSheetHydrationServiceProvider)
        .saveProfileEdit(event.change);
    if (done || !_attached) return;
    final l10n = currentAppLocalizations();
    await _surface.ask(
      title: l10n.artifactSaveFailed,
      actions: [NativeSheetAlertAction('ok', l10n.ok)],
    );
  }

  /// Mirrors the three Open WebUI-aligned notification prefs to the server when
  /// toggled from the iOS native sheet (core's
  /// [syncNotificationPrefsToServer]). Fire-and-forget: local persistence has
  /// already succeeded, so a failed sync only loses cross-device parity.
  void _syncNotificationPrefsToServer({
    bool? enabled,
    bool? sound,
    bool? soundAlways,
  }) {
    unawaited(
      syncNotificationPrefsToServer(
        ref.read(apiServiceProvider),
        enabled: enabled,
        sound: sound,
        soundAlways: soundAlways,
      ),
    );
  }

  Future<void> _handleNativeSheetControlChanged(
    NativeSheetControlChanged event,
    SettingsEventSource source, {
    int? memoryVisit,
    HermesConnectionPress? hermesPress,
  }) async {
    final value = event.value;
    final owner = _controlOwner();
    try {
      // Accountless (Hermes, Direct, Apple) "Connect to Open WebUI" row.
      // Dismiss the native sheet and route into the OWUI connect flow (the
      // router allows the serverConnection route for accountless users).
      if (event.id == 'add-owui-server') {
        if (source == SettingsEventSource.nativeSheet) {
          NavigationService.openOpenWebUIConnectFromNativeSheet();
        } else {
          NavigationService.router.goNamed(RouteNames.serverConnection);
        }
        return;
      }

      if (await _handleNativeAccountAction(
        event.id,
        value,
        hermesPress: hermesPress,
      )) {
        return;
      }

      if (event.id.startsWith('tts-voice-pick:')) {
        await _handleNativeTtsVoicePick(event);
        return;
      }

      if (event.id == 'tts-voice-picker' && value is String) {
        await _handleNativeTtsVoiceSelection(
          value == '__default__' ? ttsSystemDefaultVoiceId : value,
        );
        return;
      }

      final l10n = currentAppLocalizations();
      for (final module in ref.read(settingsPageModulesProvider)) {
        final handled = module is HermesSettingsPages
            ? module.handleChange(
                event.id,
                value,
                l10n,
                hermesPress: hermesPress,
              )
            : module.handleChange(event.id, value, l10n);
        if (await handled) return;
      }

      if (event.id == pushTargetSignInActionId && value is String) {
        await _signInForPush(value);
        return;
      }

      if (event.id == nativePushEnabledId && value is bool) {
        await _setPushEnabled(value);
        return;
      }

      if (event.id == nativePushAutoUpdateId && value is bool) {
        await ref.read(pushPluginUpdatesProvider.notifier).setAutomatic(value);
        return;
      }

      if (await _handlePushOption(event.id)) return;

      if (_memoryPages.handle(event.id, value, visit: memoryVisit)) return;

      switch (event.id) {
        case 'voice-barge-in' || 'voice-hold-to-talk' when value is bool:
          final settings = ref.read(appSettingsProvider.notifier);
          await (event.id == 'voice-barge-in'
              ? settings.setVoiceBargeInEnabled(value)
              : settings.setVoiceHoldToTalk(value));
        case 'assistant-call-ends-after-answer' when value is bool:
          await ref
              .read(appSettingsProvider.notifier)
              .setAssistantCallEndsAfterAnswer(value);
        case 'stt-silence-duration':
          final ms = switch (value) {
            final int i => i,
            final double d => d.round(),
            _ => int.tryParse('$value'),
          };
          if (ms != null) {
            await ref
                .read(appSettingsProvider.notifier)
                .setVoiceSilenceDuration(ms);
          }
        case nativeAccountAutoSendId || nativeDeviceAutoSendId:
        case nativeAccountReadFinishedId || nativeDeviceReadFinishedId:
          if (value is! bool) return;
          await setNativeVoiceSwitch(ref.read, event.id, value).onError(
            (_, _) => _sayFailed(
              (l10n) => l10n.namedActionFailed(switch (event.id) {
                nativeAccountAutoSendId ||
                nativeDeviceAutoSendId => l10n.voiceAutoSend,
                _ => l10n.readFinishedAnswers,
              }),
            ),
          );
          await _refreshNativeVoiceDetail();
        case 'tts-speed':
          final speed = double.tryParse('$value');
          if (speed != null) {
            await ref.read(appSettingsProvider.notifier).setTtsSpeed(speed);
          }
        case 'tts-preview':
          final text = value is String ? value : null;
          if (text == null || text.isEmpty) return;
          if (!ref.read(voiceSamplesAllowedProvider)) return;
          final controller = ref.read(textToSpeechControllerProvider.notifier);
          final speechState = ref.read(textToSpeechControllerProvider);
          if (speechState.isSpeaking || speechState.isBusy) {
            await controller.stop();
          } else {
            await controller.toggleForMessage(
              messageId: kSpeechPreviewId,
              text: text,
            );
          }
        case final id when id.startsWith(nativeDetailRetryPrefix):
          final page = id.substring(nativeDetailRetryPrefix.length);
          final pages = ref.read(nativeSheetHydrationServiceProvider);
          // It changes nothing, and can take long: later changes don't wait.
          unawaited(pages.retryDetail(page, l10n));
        // The changes behind these don't wait for the server.
        case memoryEnabledId when value is bool:
          unawaited(_accountChoices.setMemory(_controlHandled!, value));
        case systemPromptPageId when value is String:
          unawaited(_accountChoices.setPrompt(_controlHandled!, value));
        case nativeSystemPromptRetryId:
          unawaited(_accountChoices.retryPrompt(_controlHandled!));
        case 'stt-engine':
          if (value == SttPreference.serverOnly.name) {
            await ref
                .read(appSettingsProvider.notifier)
                .setSttPreference(SttPreference.serverOnly);
            await _refreshNativeVoiceDetail();
          } else if (value == SttPreference.deviceOnly.name) {
            await ref
                .read(appSettingsProvider.notifier)
                .setSttPreference(SttPreference.deviceOnly);
            await _refreshNativeVoiceDetail();
          }
        case 'stt-language-code':
          if (value is String) {
            final normalized = SettingsService.normalizeSttLanguageCode(value);
            if (normalized != null ||
                SettingsService.isSttLanguageAutoInput(value)) {
              await ref
                  .read(appSettingsProvider.notifier)
                  .setSttLanguageCode(normalized);
              await _refreshNativeVoiceDetail();
            } else {
              DebugLogger.validation(
                'Ignoring invalid native STT language code',
                scope: 'native/sheet',
                data: {'value': value},
              );
              await _refreshNativeVoiceDetail();
            }
          }
        case 'tts-engine':
          final notifier = ref.read(appSettingsProvider.notifier);
          if (value == TtsEngine.server.name) {
            await notifier.setTtsEngineSelection(TtsEngine.server);
            await _refreshNativeVoiceDetail();
          } else if (value == TtsEngine.device.name) {
            await notifier.setTtsEngineSelection(TtsEngine.device);
            await _refreshNativeVoiceDetail();
          }
        case 'voice-call-mode':
          final mode = VoiceCallMode.values
              .where((mode) => mode.name == value)
              .firstOrNull;
          if (mode != null) {
            await ref.read(appSettingsProvider.notifier).setVoiceCallMode(mode);
            await _refreshNativeVoiceDetail();
          }
        case 'voice-provider-connection':
          if (value is String) {
            await _chooseNativeVoiceProvider(value);
            await _refreshNativeVoiceDetail(NativeSheetRoutes.voiceProvider);
          }
        case final id when nativeVoiceProviderFieldIds.containsKey(id):
          final current = ref.read(appSettingsProvider).directVoiceProvider;
          if (value is String && current != null) {
            await ref
                .read(appSettingsProvider.notifier)
                .setDirectVoiceProvider(
                  current.withField(nativeVoiceProviderFieldIds[id]!, value),
                );
            await _refreshNativeVoiceDetail(NativeSheetRoutes.voiceProvider);
          }
        case 'theme-light':
          final mode = ThemeMode.values.asNameMap()[value];
          if (mode != null) {
            await ref
                .read(appThemeModeProvider.notifier)
                .setTheme(mode)
                .onError((_, _) => _sayFailed((l10n) => l10n.errorMessage));
          }
          await _refreshNativeAppearanceDetail();
        case 'language':
          if (value == 'system') {
            await ref.read(appLocaleProvider.notifier).setLocale(null);
          } else if (value is String && value.isNotEmpty) {
            final locale = _localeFromNativeTag(value);
            if (locale != null) {
              await ref.read(appLocaleProvider.notifier).setLocale(locale);
            }
          }
        case 'theme-palette':
          if (value is String && value.isNotEmpty) {
            await ref.read(appThemePaletteProvider.notifier).setPalette(value);
            await _refreshNativeAppearanceDetail();
          }
        case nativeSlidingSidebarId:
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setSlidingSidebarEnabled(value);
          }
        case nativeCitationBackgroundId:
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setCitationBackground(value);
          }
        case 'notifications-enabled' || nativeNotificationOtherChatsId:
          if (value is bool) {
            final settings = ref.read(appSettingsProvider.notifier);
            if (event.id == nativeNotificationOtherChatsId) {
              await settings.setDeviceNotificationsEnabled(value);
            } else {
              await settings.setNotificationsEnabled(value);
              _syncNotificationPrefsToServer(enabled: value);
            }
            // The options under the switch come and go with it.
            unawaited(
              ref
                  .read(nativeSheetHydrationServiceProvider)
                  .hydrateDetail(NativeSheetRoutes.notificationSettings),
            );
            if (value) {
              // Best-effort OS permission on opt-in; OS governs delivery.
              final answer = await ref
                  .read(notificationPermissionProvider.notifier)
                  .request();
              if (answer != NotificationPermission.allowed) {
                _sayFailed((l10n) => l10n.notificationsPermissionDenied);
              }
            }
          }
        case nativeNotificationSystemSettingsId:
          final opened = await ref
              .read(localNotificationServiceProvider)
              .openSystemSettings();
          if (!opened) {
            _sayFailed((l10n) => l10n.notificationSystemSettingsOpenFailed);
          }
        case nativeNotificationCalendarExactId:
          await ref
              .read(localNotificationServiceProvider)
              .requestExactReminders();
          // Moves the scheduled reminders onto exact alarms if it was allowed,
          // then drops the row.
          await ref.read(calendarReminderSchedulerProvider).sync();
          unawaited(
            ref
                .read(nativeSheetHydrationServiceProvider)
                .hydrateDetail(NativeSheetRoutes.notificationSettings),
          );
        case nativeDeviceSttLanguageId:
          final context = NavigationService.context;
          if (context == null || !context.mounted) return;
          await showDeviceSttLanguagePickerSheet(
            context,
            ref,
            ref.read(appSettingsProvider),
          );
          await _refreshNativeVoiceDetail();
        case 'notification-in-app-banner':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationInAppBanner(value);
          }
        case 'notification-system':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationSystem(value);
          }
        case 'notification-sound':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationSound(value);
            _syncNotificationPrefsToServer(sound: value);
            // Always play sound can be changed only while Sound is on.
            unawaited(
              ref
                  .read(nativeSheetHydrationServiceProvider)
                  .hydrateDetail(NativeSheetRoutes.notificationSettings),
            );
          }
        case 'notification-sound-always':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationSoundAlways(value);
            _syncNotificationPrefsToServer(soundAlways: value);
          }
        case 'notification-chat':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationChatEnabled(value);
          }
        case 'notification-channel':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationChannelEnabled(value);
          }
        case 'notification-scheduled':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationScheduledEnabled(value);
          }
        case nativeNotificationWaitingId:
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationWaitingEnabled(value);
          }
        case 'notification-owui-scheduled':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationOpenWebUiScheduledEnabled(value);
          }
        case 'notification-calendar':
          if (value is bool) {
            await ref
                .read(appSettingsProvider.notifier)
                .setNotificationCalendarEnabled(value);
            await ref.read(calendarReminderSchedulerProvider).sync();
            // The exact-timing row under the switch comes and goes with it.
            unawaited(
              ref
                  .read(nativeSheetHydrationServiceProvider)
                  .hydrateDetail(NativeSheetRoutes.notificationSettings),
            );
          }
        case 'transport-auto':
          await ref
              .read(appSettingsProvider.notifier)
              .setSocketTransportMode('auto');
        case 'transport-streaming':
          await ref
              .read(appSettingsProvider.notifier)
              .setSocketTransportMode('ws');
        case 'transport-mode':
          if (value == 'ws' || value == 'streaming') {
            await ref
                .read(appSettingsProvider.notifier)
                .setSocketTransportMode('ws');
          } else if (value == 'polling' || value == 'auto') {
            await ref
                .read(appSettingsProvider.notifier)
                .setSocketTransportMode('auto');
          }
        case 'current-password':
        case 'new-password':
        case 'confirm-password':
          // Typed into the draft only: nothing is sent before Done.
          if (value is String) _nativeSheetDraftValues[event.id] = value;
        case nativePasswordSaveActionId:
          await _changeNativePassword();
      }
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-sheet-control-failed',
        scope: 'native/sheet',
        error: error,
        stackTrace: stackTrace,
      );
      if (_attached && owner == _controlOwner()) {
        _sayFailed((l10n) => l10n.errorMessage);
      }
    }
  }

  /// Makes the connection with [profileId] the Voice provider, or clears it.
  Future<void> _chooseNativeVoiceProvider(String profileId) async {
    final notifier = ref.read(appSettingsProvider.notifier);
    if (profileId == nativeNoVoiceProviderId) {
      await notifier.setDirectVoiceProvider(null);
      return;
    }
    // Connections still loading are not gone: the choice waits for them.
    final profiles = ref.read(directConnectionProfilesProvider).value;
    if (profiles == null) return;
    final profile = profiles
        .where(canBeVoiceProvider)
        .where((profile) => profile.id == profileId)
        .firstOrNull;
    await notifier.setDirectVoiceProvider(
      profile == null
          ? null
          : DirectVoiceProviderSettings.forConnection(
              profile,
              current: ref.read(appSettingsProvider).directVoiceProvider,
            ),
    );
  }

  /// Redraws Appearance after its scheme or palette changed, so its rows show
  /// the choice -- the palette's name and swatch, the scheme tiles painted in
  /// the new palette -- rather than the rows the sheet was opened with.
  Future<void> _refreshNativeAppearanceDetail() {
    return ref
        .read(nativeSheetHydrationServiceProvider)
        .hydrateDetail(NativeSheetRoutes.appearance);
  }

  /// Redraws the Voice pages from [detailId], the one the change came from.
  Future<void> _refreshNativeVoiceDetail([
    String detailId = NativeSheetRoutes.voice,
  ]) {
    return ref
        .read(nativeSheetHydrationServiceProvider)
        .hydrateDetail(detailId);
  }

  /// Done on Change Password: the draft's three fields, sent once.
  Future<void> _changeNativePassword() async {
    final current = _nativeSheetDraftValues['current-password'];
    final next = _nativeSheetDraftValues['new-password'];
    final confirm = _nativeSheetDraftValues['confirm-password'];
    // Nothing typed since the last Done -- tapped again, or on a page with
    // no form -- leaves the page as it says.
    if ([current, next, confirm].every((text) => text?.isEmpty ?? true)) {
      return;
    }
    final l10n = currentAppLocalizations();
    // Whatever the outcome, the page starts over with it said on the page,
    // and nothing typed stays behind.
    _forgetPasswordDraft();
    final visit = _passwordVisit;
    String? outcome;
    if (current == null ||
        current.isEmpty ||
        next == null ||
        next.isEmpty ||
        confirm == null ||
        confirm.isEmpty) {
      outcome = l10n.passwordFieldsRequired;
    } else if (confirm != next) {
      outcome = l10n.passwordsDoNotMatch;
    } else {
      try {
        await ref
            .read(accountProfileProvider.notifier)
            .updatePassword(password: current, newPassword: next);
      } catch (error, stackTrace) {
        DebugLogger.error(
          'settings-password-change-failed',
          scope: 'settings/profile',
          error: error,
          stackTrace: stackTrace,
        );
        outcome = passwordChangeFailureText(error, l10n);
      }
    }
    // The page was left, or opened again, while the change was sent: the
    // outcome is not put over what that visit shows, nor ends the AutoFill
    // context of fields that are not the ones it was sent from.
    if (visit != _passwordVisit) return;
    // AutoFill (Android's, through the Flutter fields) offers to save the
    // new password once its fields' context ends with the change made; a
    // refused change saves nothing.
    TextInput.finishAutofillContext(shouldSave: outcome == null);
    // Changed, the page says so in place of its fields, with nothing left
    // to send or to lose; refused, it starts over saying why.
    await _surface.applyDetail(
      buildNativePasswordDetail(
        l10n,
        passwordChangeEnabled: true,
        changed: outcome == null,
        subtitle: outcome,
      ),
    );
  }

  void _forgetPasswordDraft() {
    _nativeSheetDraftValues.remove('current-password');
    _nativeSheetDraftValues.remove('new-password');
    _nativeSheetDraftValues.remove('confirm-password');
  }

  /// The Change Password page opened or closed: what was typed is forgotten,
  /// and a change still being sent no longer reports on the page.
  void _startPasswordVisit() {
    _forgetPasswordDraft();
    _passwordVisit++;
  }

  /// The page listing the accounts to sign out of, read again after one
  /// signed out, so it no longer offers that account.
  Future<void> _refreshSignOutPage() => ref
      .read(nativeSheetHydrationServiceProvider)
      .hydrateDetail(nativeAccountSignOutOfDetailId);

  /// Turns push on or off from the Notifications page's switch. The page
  /// shows the push targets row once push is on, and their statuses once
  /// setup has run, so it is drawn again at both points. A failure is logged
  /// once.
  Future<void> _setPushEnabled(bool value) {
    final hydration = ref.read(nativeSheetHydrationServiceProvider);
    return setPushEnabledFromNativeSheet(
      coordinator: ref.read(pushCoordinatorProvider.notifier),
      enabledNow: () => ref.read(pushCoordinatorProvider).enabled,
      value: value,
      refresh: () async {
        await hydration.hydrateDetail(NativeSheetRoutes.notificationSettings);
        await hydration.hydrateDetail(NativeSheetRoutes.pushTargets);
      },
      onError: (message, error, stackTrace) {
        DebugLogger.error(
          message,
          scope: 'native-sheet',
          error: error,
          stackTrace: stackTrace,
        );
        // As the Flutter switch did: a switch that did not go through says
        // so.
        if (message == 'native-push-toggle-failed') {
          _sayFailed((l10n) => l10n.namedActionFailed(l10n.pushEnabledTitle));
        }
      },
    );
  }

  /// Push's other rows on the Notifications page: the system settings while
  /// notifications are blocked, and with Advanced on, Android's delivery
  /// service and distributor, and resetting the keys. Returns whether [id]
  /// was one of them.
  Future<bool> _handlePushOption(String id) async {
    final coordinator = ref.read(pushCoordinatorProvider.notifier);
    final hydration = ref.read(nativeSheetHydrationServiceProvider);
    if (id == nativePushPermissionId) {
      final opened = await ref
          .read(localNotificationServiceProvider)
          .openSystemSettings();
      if (!opened) {
        _sayFailed((l10n) => l10n.notificationSystemSettingsOpenFailed);
      }
      return true;
    }
    if (id == nativePushDistributorsRetryId) {
      // The page asks again as it is drawn again.
      await hydration.hydrateDetail(NativeSheetRoutes.notificationSettings);
      return true;
    }
    if (id == nativePushResetKeysId) {
      // Subscriptions are released and set up again: the pages show how
      // that went once it has, and say so if it did not.
      unawaited(
        coordinator
            .resetKeys()
            .catchError((Object error, StackTrace stack) {
              DebugLogger.error(
                'push-reset-keys-failed',
                scope: 'native-sheet',
                error: error,
                stackTrace: stack,
              );
              _sayFailed((l10n) => l10n.namedActionFailed(l10n.pushResetKeys));
            })
            .whenComplete(() async {
              await hydration.hydrateDetail(
                NativeSheetRoutes.notificationSettings,
              );
              await hydration.hydrateDetail(NativeSheetRoutes.pushTargets);
            }),
      );
      return true;
    }
    final push = ref.read(pushCoordinatorProvider);
    final PushAndroidTransport? transport;
    final String? distributor;
    if (id.startsWith(nativePushDeliveryPrefix)) {
      transport = PushAndroidTransport.tryParse(
        id.substring(nativePushDeliveryPrefix.length),
      );
      distributor = transport == PushAndroidTransport.unifiedPush
          ? push.distributor ?? hydration.pushDistributors?.firstOrNull
          : push.distributor;
    } else if (id.startsWith(nativePushDistributorPrefix)) {
      transport = push.androidTransport;
      distributor = id.substring(nativePushDistributorPrefix.length);
    } else {
      return false;
    }
    try {
      await coordinator.setAndroidTransport(
        transport,
        distributor: distributor,
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'push-delivery-change-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      // The page is drawn again with whatever choice stands; it says the
      // one asked for did not go through.
      _sayFailed((l10n) => l10n.namedActionFailed(l10n.pushDeliveryTitle));
    }
    await hydration.hydrateDetail(NativeSheetRoutes.notificationSettings);
    return true;
  }

  /// Signs in to the Open WebUI account behind push target [scope], from its
  /// push page's Sign In row; the native sheet has closed for it. Another
  /// account is switched to, opening its sign-in when it needs one. For the
  /// account in use, which the app still takes for signed in while its
  /// server refused push, the session is checked: one that still works sets
  /// push up again, and an expired one goes through the app's own
  /// sign-in-again flow.
  Future<void> _signInForPush(String scope) async {
    final target = ref.read(pushStateIfUsedProvider)?.targets[scope]?.target;
    if (target is! OpenWebUiPushTarget) return;
    final context = NavigationService.context;
    if (context == null || !context.mounted) return;
    // Read now: the page may not outlast the switch.
    final container = ProviderScope.containerOf(context, listen: false);
    final router = NavigationService.router;
    final result = await switchToSavedAccount(context, ref, target.accountId);
    if (result != OpenWebUiAccountChangeResult.alreadyActive) return;
    if (await recheckActiveAccountSession(container)) {
      unawaited(
        container
            .read(pushCoordinatorProvider.notifier)
            .retry(scope)
            .catchError((Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'push-retry-failed',
                scope: 'settings/push',
                error: error,
                stackTrace: stackTrace,
              );
            }),
      );
    } else if (container
            .read(authStateManagerProvider)
            .asData
            ?.value
            .hasValidToken !=
        true) {
      // One kept without an answer from its server shows the connection issue.
      openActiveAccountSignIn(router);
    }
  }

  /// Says a short message where Settings is, in the language the app is in now.
  /// Says that something did not go through.
  void _sayFailed(String Function(AppLocalizations l10n) message) {
    final l10n = currentAppLocalizations();
    // An alert stays until it is answered; what comes next doesn't wait.
    unawaited(_surface.say(l10n, message(l10n), isError: true));
  }

  Future<void> _handleNativeTtsVoicePick(
    NativeSheetControlChanged event,
  ) async {
    final encoded = event.id.substring('tts-voice-pick:'.length);
    final voiceKey = Uri.decodeComponent(encoded);
    final fallbackDisplayName = event.value is String
        ? event.value as String
        : null;
    await _handleNativeTtsVoiceSelection(
      voiceKey == '__default__' ? ttsSystemDefaultVoiceId : voiceKey,
      fallbackDisplayName: fallbackDisplayName,
    );
  }

  Future<void> _handleNativeTtsVoiceSelection(
    String voiceKey, {
    String? fallbackDisplayName,
  }) async {
    final settings = ref.read(appSettingsProvider);
    final notifier = ref.read(appSettingsProvider.notifier);

    if (voiceKey == ttsSystemDefaultVoiceId) {
      if (settings.ttsEngine == TtsEngine.server) {
        await notifier.setTtsServerVoiceSelection(null, null);
      } else {
        await notifier.setTtsDeviceVoiceSelection(null, null);
      }
      await _refreshNativeVoiceDetail();
      return;
    }

    var selectedId = voiceKey;
    var displayName = fallbackDisplayName ?? voiceKey;
    final l10n = currentAppLocalizations();
    try {
      final ttsService = ref.read(textToSpeechServiceProvider);
      await ttsService.updateSettings(engine: settings.ttsEngine);
      final voices = await ttsService.getAvailableVoices();
      final selected = findTtsVoiceOption(
        l10n,
        settings.ttsEngine,
        voices,
        voiceKey,
      );
      if (selected != null) {
        selectedId = selected.id;
        displayName = selected.label;
      }
    } catch (error, stackTrace) {
      DebugLogger.warning(
        'native-tts-voice-selection-lookup-failed',
        scope: 'native/sheet',
        data: {'error': error, 'stackTrace': stackTrace},
      );
    }

    if (settings.ttsEngine == TtsEngine.server) {
      await notifier.setTtsServerVoiceSelection(selectedId, displayName);
    } else {
      await notifier.setTtsDeviceVoiceSelection(selectedId, displayName);
    }
    await _refreshNativeVoiceDetail();
  }
}

Locale? _localeFromNativeTag(String code) {
  final normalized = code.replaceAll('_', '-');
  final parts = normalized.split('-');
  if (parts.isEmpty || parts.first.isEmpty) return null;

  final language = parts.first;
  String? script;
  String? country;

  for (var i = 1; i < parts.length; i++) {
    final part = parts[i];
    if (part.length == 4) {
      script = '${part[0].toUpperCase()}${part.substring(1).toLowerCase()}';
    } else if (part.length == 2 || part.length == 3) {
      country = part.toUpperCase();
    }
  }

  return Locale.fromSubtags(
    languageCode: language,
    scriptCode: script,
    countryCode: country,
  );
}
