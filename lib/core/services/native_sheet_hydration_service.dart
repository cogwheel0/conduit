import 'dart:async';

import 'package:flutter/foundation.dart'
    show LicenseParagraph, LicenseRegistry, TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show ProviderListenable;
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import 'package:conduit_core/features/chat/services/quick_pill_catalog.dart';
import 'package:conduit_core/features/native_screens/native_screen_choice.dart'
    show nativeScreensOfferedProvider;
import 'package:conduit_core/utils/model_system_prompt.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';

import '../../features/chat/providers/text_to_speech_provider.dart';
import '../../features/chat/services/voice_input_service.dart'
    show
        localVoiceRecognitionAvailableProvider,
        serverVoiceRecognitionAvailableProvider;

import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        captureOpenWebUiReasoningPickTarget,
        chatDataControlsEntryVisibleProvider,
        modelControlChoicesProvider,
        modelControlStates,
        selectReasoningEffortForModel;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/theme/theme_extensions.dart';
import '../../shared/theme/tweakcn_themes.dart';

import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show isTerminalAgentModel;
import 'package:conduit_core/utils/model_display_name.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_memory.dart';
import 'package:conduit_core/models/tool.dart';

import '../network/image_header_utils.dart';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/user_display_name.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart'
    show PrimaryAccountKind, primaryAccountKindProvider;
import 'package:conduit_core/features/automations/providers/automation_providers.dart'
    show scheduledTasksEntryVisibleProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAvailableProvider;
import 'package:conduit_core/features/integrations/providers/personal_connections_providers.dart'
    show personalConnectionsEntryVisibleProvider;
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart'
    show notificationTargetsAvailableProvider;
import 'package:conduit_core/navigation/routes.dart'
    show permittedWorkspaceSections;
import 'package:conduit_core/features/workspace/providers/workspace_capabilities_provider.dart'
    show workspaceCapabilitiesProvider;

import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import '../../features/push/widgets/push_target_actions.dart'
    show pushTargetNeedsAttention, pushTargetTitle;
import '../../features/notifications/services/local_notification_service.dart'
    show localNotificationServiceProvider;

import '../utils/model_icon_utils.dart';
import '../utils/model_logos.dart';

import 'package:conduit_core/utils/model_sort_utils.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show
        appleOnDeviceEnabledProvider,
        applePccEnabledProvider,
        applePccPlatformSupportedProvider,
        directConnectionProfilesProvider;

import '../utils/native_sheet_utils.dart';
import 'native_sheet_avatar_bytes_hydrator.dart';
import 'native_sheet_bridge.dart';
import '../../features/release_notes/data/release_links.dart';
import '../../features/release_notes/data/release_notes_repository.dart';
import '../../features/release_notes/release_notes_presenter.dart'
    show latestBundledReleaseNotesForVersion;
import 'package:conduit_core/features/support/support_links.dart';
import '../../features/settings/pages/webhook_settings_pages.dart'
    show readNotificationTargets, webhookListPageId;
import '../../features/settings/pages/direct_connection_settings_page_builders.dart'
    show directAccountsChildPages;
import '../../features/settings/pages/push_page_ids.dart'
    show buildPushTargetLoadingPage;
import '../../features/settings/pages/push_settings_pages.dart'
    show buildPushPrivacyPage, pushTargetChildPages;
import '../../features/settings/settings_page_module.dart';
import '../../features/settings/settings_pages.dart';
import '../../features/chat/widgets/model_control_labels.dart';
import '../../platform/conduit_platform_apis.g.dart'
    show PlatformNativeSheetModelControl;
import '../../shared/services/navigation_service.dart';

import 'package:conduit_core/features/chat/server_speech/direct_voice_provider_settings.dart';
import 'package:conduit_core/features/chat/server_speech/server_speech_providers.dart';
import 'package:conduit_core/services/settings_service.dart';

import '../../shared/theme/theme_providers.dart';
import '../../shared/services/app_package_info.dart';
import '../utils/account_display.dart';
import '../../shared/utils/model_picker_subtitles.dart';

final nativeSheetHydrationServiceProvider =
    Provider<NativeSheetHydrationService>(NativeSheetHydrationService.new);

final nativeSheetAvatarBytesHydratorProvider =
    Provider<NativeSheetAvatarBytesHydrator>(
      (_) => NativeSheetAvatarBytesHydrator(),
    );

@visibleForTesting
class NativeSheetHydrationGeneration {
  int _current = 0;

  int begin() => ++_current;

  bool isActive(int generation) => generation == _current;

  void finish(int generation) {
    if (isActive(generation)) {
      _current += 1;
    }
  }
}

@visibleForTesting
class NativeSheetPresentationAdmission {
  bool _active = false;

  bool tryBegin() {
    if (_active) return false;
    _active = true;
    return true;
  }

  void finish() => _active = false;
}

/// Reads a provider once; both `Ref.read` and `WidgetRef.read` fit.
typedef NativeSheetProviderReader = T Function<T>(
  ProviderListenable<T> provider,
);

/// Which root rows the signed-in account is offered right now, read from the
/// providers the Flutter Settings page watches.
NativeProfileRootVisibility readNativeProfileRootVisibility(
  NativeSheetProviderReader read,
) => NativeProfileRootVisibility(
  showCalendar: read(calendarAvailableProvider),
  canManageWorkspace: read(workspaceCapabilitiesProvider).maybeWhen(
    data: (value) => permittedWorkspaceSections(value).isNotEmpty,
    orElse: () => false,
  ),
  showScheduledTasks: read(scheduledTasksEntryVisibleProvider),
  showPersonalConnections: read(personalConnectionsEntryVisibleProvider),
  showChatDataControls: read(chatDataControlsEntryVisibleProvider),
  showNotificationsWithoutAccount: read(notificationsWithoutAccountProvider),
  showLibreChatPersonalization:
      read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat,
  // Asked of iOS as Settings opens; false until it has answered.
  showLabs: read(nativeScreensOfferedProvider).value ?? false,
);

/// Whom the account card atop the native Settings root is for, and what it
/// says, read now. An Open WebUI account's card opens its profile, with
/// Accounts in a row of its own, so it does not count the others.
({AccountCardKind kind, String title, String? subtitle}) readNativeAccountCard(
  NativeSheetProviderReader read,
  AppLocalizations l10n, {
  required NativeProfileRootAccount? account,
}) {
  return accountCardSummary(
    l10n,
    signedInName: account?.displayName,
    signedInEmail: account?.email,
    accounts: read(openWebUiAccountsProvider).value ?? const [],
    hermesConnections: read(hermesConnectionsProvider),
    hermesInUseId: read(hermesEnabledProvider)
        ? read(hermesActiveConnectionIdProvider)
        : null,
    countsOthers: account == null,
    libreChatPrimary:
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? read(activeLibreChatAccountProvider)
        : null,
    libreChatAccounts:
        read(libreChatRegistryProvider).value?.accounts ?? const [],
  );
}

/// Which speech engines can work now, read from the providers the voice
/// features use. Device recognition still being checked counts as able.
NativeVoiceEngineAvailability readNativeVoiceEngineAvailability(
  NativeSheetProviderReader read,
) {
  final tts = read(textToSpeechServiceProvider);
  return NativeVoiceEngineAvailability(
    deviceRecognition:
        read(localVoiceRecognitionAvailableProvider).value ?? true,
    serverRecognition: read(serverVoiceRecognitionAvailableProvider),
    deviceSpeech: tts.deviceEngineAvailable || !tts.isInitialized,
    serverSpeech: read(serverSpeechProviderProvider)?.canSynthesize == true,
  );
}

/// The language the app is set to, as the App Language row names it: a
/// language tag, or `system`.
String readNativeAppLanguageTag(NativeSheetProviderReader read) =>
    read(appLocaleProvider)?.toLanguageTag() ?? 'system';

/// The saved Open WebUI accounts besides the active one, read now; null
/// when they could not be read.
int? readNativeOtherAccountCount(NativeSheetProviderReader read) {
  final others = read(
    openWebUiAccountsProvider,
  ).value?.where((entry) => !entry.isActive).length;
  if (others == null) return null;
  // Saved LibreChat accounts are others too: signing out of every account
  // would forget them, and their chats, with this one. Not read yet, there
  // may be some.
  final libreChatAccounts = read(libreChatRegistryProvider).value?.accounts;
  if (libreChatAccounts == null) return null;
  return others + libreChatAccounts.length;
}

/// The page that signs out of one saved account, read now.
NativeSheetDetailConfig readNativeAccountSignOutDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => buildNativeAccountSignOutDetail(
  l10n,
  accounts: read(openWebUiAccountsProvider).value,
  libreChatAccounts:
      read(libreChatRegistryProvider).value?.accounts ?? const [],
);

/// The Add Account page, read now.
NativeSheetDetailConfig readNativeAddAccountDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => buildNativeAddAccountDetail(
  l10n,
  libreChatEnabled: read(libreChatBackendEnabledProvider),
);

/// The native Accounts page, read now.
NativeSheetDetailConfig readNativeAccountsDetail(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) {
  // The Apple toggles default to on: only where Apple Intelligence can exist
  // are they rows.
  final apple = read(applePccPlatformSupportedProvider);
  final libreChatSession = read(libreChatSessionProvider).value;
  return buildNativeAccountsDetail(
    l10n,
    libreChatEnabled: read(libreChatBackendEnabledProvider),
    libreChatAccounts:
        read(libreChatRegistryProvider).value?.accounts ?? const [],
    libreChatInChargeId:
        read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat
        ? read(activeLibreChatAccountProvider)?.id
        : null,
    // Only a session known to be signed in is shown in use: one that could
    // not be read keeps its sign-in a tap away.
    libreChatInChargeSignedIn: libreChatSession is LibreChatSignedInState,
    accounts: read(openWebUiAccountsProvider).value,
    hermesConnections: read(hermesConnectionsProvider),
    hermesInUseId: read(hermesEnabledProvider)
        ? read(hermesActiveConnectionIdProvider)
        : null,
    directProfiles: read(directConnectionProfilesProvider).value,
    appleOnDevice: apple && read(appleOnDeviceEnabledProvider),
    applePcc: apple && read(applePccEnabledProvider),
    pushAttention: readNativePushAttention(read),
  );
}

/// The push scopes whose setup needs the user, where push is on: the
/// account rows say so, as the Flutter account rows' chip did.
Set<String> readNativePushAttention(NativeSheetProviderReader read) {
  final push = read(pushStateIfUsedProvider);
  return {
    if (push != null && push.enabled)
      for (final target in push.targets.values)
        if (pushTargetNeedsAttention(target)) target.scope,
  };
}

/// The pages of the push targets that need the user, which the Accounts
/// rows' menus open.
List<NativeSheetDetailConfig> readNativePushAttentionPages(
  NativeSheetProviderReader read,
  AppLocalizations l10n,
) => [
  for (final scope in readNativePushAttention(read))
    buildPushTargetLoadingPage(l10n, scope),
];

/// Waits for what the native Accounts page shows from secure storage:
/// LibreChat's saved accounts, rather than showing none, and the session of
/// the one in charge, which while loading is neither signed in nor out.
Future<void> settleNativeAccountsDetail(NativeSheetProviderReader read) async {
  // Not for ever: storage that does not answer leaves the accounts as the
  // providers have them.
  const patience = Duration(seconds: 2);
  try {
    await read(libreChatRegistryProvider.future).timeout(patience);
    if (read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat) {
      await read(libreChatSessionProvider.future).timeout(patience);
    }
  } catch (error) {
    DebugLogger.warning(
      'native-accounts-librechat-unreadable',
      scope: 'native-sheet/hydration',
      data: {'error': error.runtimeType.toString()},
    );
  }
}

/// The native Settings root on screen and the account it was built for.
final class _NativeProfileRoot {
  const _NativeProfileRoot({
    required this.account,
    required this.api,
    required this.userId,
  });

  final NativeProfileRootAccount? account;
  final Object? api;
  final String? userId;
}

@visibleForTesting
ReasoningEffortPolicy nativeModelSelectorReasoningEffortPolicy(
  bool hydrated,
  ReasoningEffortPolicy hydratedPolicy,
) => hydrated ? hydratedPolicy : ReasoningEffortPolicy.unsupported;

@visibleForTesting
({ReasoningEffortPolicy policy, String value})
nativeHydratedServerReasoningEffort({
  required Model model,
  required ServerModelReasoningEffort detail,
  String? personalizationEffort,
  String? localEffort,
}) {
  final modelEffort = detail.value ?? modelConfiguredReasoningEffort(model);
  // Offer the picker for every server model that does not explicitly refuse
  // the parameter (issue #779). The user-level fallback stays restricted to
  // advertising models, mirroring configuredReasoningEffortProvider.
  final policy = model.explicitlyRejectsReasoningEffort
      ? ReasoningEffortPolicy.unsupported
      : ReasoningEffortPolicy.generic;
  final fallback = model.advertisesReasoningEffort
      ? personalizationEffort
      : null;
  return (
    policy: policy,
    value:
        policy.effectiveConfiguredEffort(
          localEffort ?? modelEffort ?? fallback,
        ) ??
        kAutomaticReasoningEffort,
  );
}

class NativeSheetHydrationService {
  NativeSheetHydrationService(this._ref) {
    final sheetEvents = NativeSheetBridge.instance.events.listen((event) {
      if (event is NativeSheetDismissed) {
        _appearanceDetailPresented = false;
        // A Notifications load still on its way has no page left to fill,
        // and the pages it would hand over were forgotten with the sheet.
        _notificationsHydration.begin();
        stopFollowing(nativeSocketHealthDetailId);
      }
    });
    _ref.onDispose(sheetEvents.cancel);
    _ref.onDispose(() => _socketHealthUpdates?.cancel());
    // The native sheet keeps the rows it was handed, so a language chosen
    // inside it left every label in the old language until the sheet was
    // reopened. Hand it rows built in the new language: the root, where the
    // language is picked, and Appearance when it was opened.
    _ref.listen<Locale?>(appLocaleProvider, (previous, next) {
      if (previous == next) return;
      if (!_appearanceDetailPresented && _profileRoot == null) return;
      unawaited(_rehydrateAfterLocaleChange());
    });
  }

  final Ref _ref;
  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);
  bool _appearanceDetailPresented = false;

  /// The connection's health, followed while its page is on screen.
  StreamSubscription<SocketHealth>? _socketHealthUpdates;
  MemoryOwner? _memoryOwner;
  _NativeProfileRoot? _profileRoot;
  final NativeSheetHydrationGeneration _notificationsHydration =
      NativeSheetHydrationGeneration();
  final NativeSheetHydrationGeneration _modelSelectorHydration =
      NativeSheetHydrationGeneration();
  final NativeSheetPresentationAdmission _modelSelectorPresentation =
      NativeSheetPresentationAdmission();

  /// The account the native memory list on screen was built for. Actions taken
  /// in that list are sent for this account, so a list left open across an
  /// account switch cannot change the new account's memories.
  MemoryOwner? get memoryOwner => _memoryOwner;

  /// Records the native Settings root that was just presented, with the
  /// account it was built for, so [refreshProfileRoot] can rebuild it.
  void rememberProfileRoot(NativeProfileRootAccount? account) {
    _profileRoot = _NativeProfileRoot(
      account: account,
      api: _ref.read(apiServiceProvider),
      userId: _ref.read(currentUserProvider2)?.id,
    );
  }

  /// Rebuilds the rows of the open native Settings root, for when something
  /// it shows (Advanced, the language) changed while it was up. Nothing is
  /// sent once another account has taken over: the sheet on screen belongs to
  /// the one it was built for. Returns whether the sheet took the new rows.
  Future<bool> refreshProfileRoot() async {
    final root = _profileRoot;
    if (root == null) return false;
    if (!identical(_ref.read(apiServiceProvider), root.api) ||
        _ref.read(currentUserProvider2)?.id != root.userId) {
      _profileRoot = null;
      return false;
    }
    final ctx = NavigationService.context;
    if (ctx == null || !ctx.mounted) return false;
    final l10n = AppLocalizations.of(ctx);
    if (l10n == null) return false;
    final applied = await _surface.applyDetailPatch(
      detailId: NativeSheetRoutes.profileMenu,
      title: nativeSettingsTitle(l10n),
      items: const [],
      sections: buildNativeProfileRootSections(
        l10n,
        account: root.account,
        visibility: readNativeProfileRootVisibility(_ref.read),
        card: switch (readNativeAccountCard(
          _ref.read,
          l10n,
          account: root.account,
        )) {
          (:final title, :final subtitle, kind: _) => (
            title: title,
            subtitle: subtitle,
          ),
        },
        appLanguageTag: readNativeAppLanguageTag(_ref.read),
        otherAccountCount: readNativeOtherAccountCount(_ref.read),
      ),
    );
    // The sheet is gone (or never took a root patch); stop rebuilding it.
    if (!applied && identical(_profileRoot, root)) _profileRoot = null;
    return applied;
  }

  Future<List<Model>> loadModels({bool refreshOnError = true}) async {
    final modelsAsync = _ref.read(modelsProvider);
    if (modelsAsync.hasValue) {
      return modelsAsync.requireValue;
    }
    if (modelsAsync.hasError && refreshOnError) {
      await _ref.read(modelsProvider.notifier).refresh();
    }
    return _ref.read(modelsProvider.future);
  }

  /// [model]'s own settings for the native selector's rows, with the
  /// account's picks as stored on the server (waited for briefly: a slow
  /// read shows each control's default instead).
  Future<List<PlatformNativeSheetModelControl>> _modelControlsForSelector(
    Model? model,
    AppLocalizations? l10n,
  ) async {
    if (model == null || l10n == null || modelControlsOf(model).isEmpty) {
      return const <PlatformNativeSheetModelControl>[];
    }
    var choices = const <String, Map<String, String>>{};
    try {
      choices = await _ref
          .read(modelControlChoicesProvider.future)
          .timeout(const Duration(seconds: 1));
    } catch (error) {
      // A slow or failed read shows each control's default, or what was
      // last read; the sheet does not wait on it.
      DebugLogger.warning(
        'model-control-choices-unread',
        scope: 'native-sheet/model-controls',
        data: {'error': error.runtimeType.toString()},
      );
      choices = _ref.read(modelControlChoicesProvider).asData?.value ?? choices;
    }
    return _nativeModelControls(model, choices, l10n);
  }

  /// [model]'s control rows for the native selector under [choices].
  List<PlatformNativeSheetModelControl> _nativeModelControls(
    Model model,
    ModelControlChoices choices,
    AppLocalizations l10n,
  ) {
    return [
      for (final state in modelControlStates(model, choices))
        PlatformNativeSheetModelControl(
          key: state.control.key,
          title: modelControlTitle(l10n, state.control),
          value: state.value,
          options: [for (final option in state.control.options) option.value],
          labels: {
            for (final option in state.control.options)
              option.value: modelControlOptionLabel(
                l10n,
                state.control,
                option.value,
              ),
          },
        ),
    ];
  }

  Future<String?> presentModelSelector(
    BuildContext context, {
    required String title,
    required List<Model> models,
    String? selectedModelId,
    List<NativeSheetModelOption> leadingOptions =
        const <NativeSheetModelOption>[],
    bool allowsPinning = false,
    bool includeModelControls = false,
    bool rethrowErrors = true,
  }) async {
    // Native permits only one selector at a time. Reject overlap before a
    // second call can advance the hydration generation and silence progressive
    // avatar updates for the selector that is already visible.
    if (!_modelSelectorPresentation.tryBegin()) return null;
    int? hydrationGeneration;
    ProviderSubscription<AsyncValue<ServerModelReasoningEffort>>?
    effortSubscription;
    try {
      final api = _ref.read(apiServiceProvider);
      final container = ProviderScope.containerOf(context, listen: false);
      final l10n = AppLocalizations.of(context);
      final pinnedModelIds = allowsPinning
          ? _ref.read(effectivePinnedModelIdsProvider)
          : const <String>[];
      final orderedModels = allowsPinning
          ? sortModelsWithPinnedOrder(models, pinnedModelIds)
          : List<Model>.of(models, growable: false);
      final canTogglePinnedModels =
          allowsPinning && _ref.read(canTogglePinnedModelsProvider);
      final hasOpenWebUiAccount = _ref.read(openWebUiAccountAvailableProvider);
      final localDefaultModelId = _ref.read(appSettingsProvider).defaultModel;
      final defaultModelId = hasOpenWebUiAccount
          ? _ref
                    .read(personalizationSettingsProvider)
                    .asData
                    ?.value
                    .defaultModelId ??
                localDefaultModelId
          : localDefaultModelId;
      final layout = buildModelSelectorLayout(
        models: orderedModels,
        pinnedModelIds: pinnedModelIds,
        defaultModelId: defaultModelId,
        // A coding agent leads the list only when pinned or selected.
        fillsFallback: (model) => !isTerminalAgentModel(model),
      );
      final effortModel = orderedModels
          .where((model) => model.id == selectedModelId)
          .firstOrNull;
      // Present without waiting on the reasoning-effort probe. The sheet
      // already hydrates that row progressively, and blocking here made every
      // open feel unresponsive on a cold cache (#692).
      Future<ServerModelReasoningEffort>? effortHydration;
      var effortHydrated = effortModel == null;
      if (effortModel != null) {
        // Native has no Flutter watcher. Keep the completed probe available
        // while the sheet is open so a pick passes the setter's policy check.
        effortSubscription = _ref.listen(
          serverModelReasoningEffortProvider(effortModel),
          (_, _) {},
        );
        final effortAsync = _ref.read(
          serverModelReasoningEffortProvider(effortModel),
        );
        effortHydrated = effortAsync.hasValue;
        if (!effortHydrated) {
          effortHydration = _ref.read(
            serverModelReasoningEffortProvider(effortModel).future,
          );
        }
      }
      final effortPolicy = nativeModelSelectorReasoningEffortPolicy(
        effortHydrated,
        reasoningEffortPolicyForModel(_ref.read, effortModel),
      );
      final allowsCustomEffort = effortPolicy.allowsCustom;
      final effortOptions = effortPolicy.options;
      final controlModel = includeModelControls ? effortModel : null;
      final modelControls = await _modelControlsForSelector(controlModel, l10n);
      if (!context.mounted) return null;

      Uint8List? hermesAvatarBytes;
      if (orderedModels.any(isHermesModel)) {
        try {
          final data = await rootBundle.load(kHermesModelAvatarAsset);
          hermesAvatarBytes = data.buffer.asUint8List(
            data.offsetInBytes,
            data.lengthInBytes,
          );
        } catch (_) {
          DebugLogger.warning(
            'hermes-model-avatar-load-failed',
            scope: 'native-sheet/models',
          );
        }
        if (!context.mounted) return null;
      }

      // The native sheet can't draw SVG, so bundled model logos go over as
      // PNG bytes, rendered once per logo in the current theme's ink.
      // If startup kicked off catalog loading, wait for it before resolving
      // logo ids (without starting an asset read inside isolated widget tests).
      final pendingLogos = ModelLogos.pendingLoad;
      if (pendingLogos != null) {
        await pendingLogos;
        if (!context.mounted) return null;
      }
      // Rendered in parallel and cached across openings, so only the first
      // opening with a new logo waits for it.
      final logoInk = context.conduitTheme.textPrimary;
      final logoIds = {
        for (final model in orderedModels)
          ?modelLogoIdFromUrl(resolveModelIconUrlForModel(api, model)),
      };
      final rendered = await Future.wait(
        logoIds.map((id) => rasterizeModelLogo(id, color: logoInk)),
      );
      final logoBytes = Map.fromIterables(logoIds, rendered);
      if (!context.mounted) return null;

      final modelOptions = [
        ...leadingOptions,
        ...orderedModels.map((model) {
          if (isHermesModel(model)) {
            return NativeSheetModelOption(
              id: model.id,
              name: model.name,
              subtitle: model.description,
              avatarBytes: hermesAvatarBytes,
              tags: model.modelTags,
            );
          }
          final avatarUrl = resolveModelIconUrlForModel(api, model);
          // A system symbol is UIKit's to draw, so hand the native sheet the
          // symbol name instead of an image reference it cannot fetch.
          final symbolName = nativeSymbolNameFromUrl(avatarUrl);
          // Friendly names, with the full id underneath whenever the name
          // was derived from it.
          final name = displayNameForModel(model);
          final subtitle = modelPickerSubtitle(
            model,
            apple: appleModelPickerSubtitles(l10n),
          );
          if (symbolName != null) {
            return NativeSheetModelOption(
              id: model.id,
              name: name,
              subtitle: subtitle,
              sfSymbol: symbolName,
              tags: modelPickerTags(model),
            );
          }
          final logoId = modelLogoIdFromUrl(avatarUrl);
          if (logoId != null) {
            return NativeSheetModelOption(
              id: model.id,
              name: name,
              subtitle: subtitle,
              avatarBytes: logoBytes[logoId],
              tags: modelPickerTags(model),
            );
          }
          final avatarHeaders = avatarUrl == null
              ? const <String, String>{}
              : buildImageHeadersForUrlFromContainer(container, avatarUrl) ??
                    const <String, String>{};
          return NativeSheetModelOption(
            id: model.id,
            name: name,
            subtitle: subtitle,
            avatarUrl: avatarUrl,
            avatarHeaders: avatarHeaders,
            tags: modelPickerTags(model),
          );
        }),
      ];

      // Present immediately. Same-server custom-TLS URLs are withheld from
      // native URLSession because it cannot inherit Dart's TLS identity/trust;
      // those rows use initials until Dart progressively supplies bytes.
      final bridge = NativeSheetBridge.instance;
      final avatarHydrator = _ref.read(nativeSheetAvatarBytesHydratorProvider);
      final nativePresentationOptions = avatarHydrator
          .prepareForNativePresentation(api: api, options: modelOptions);
      final activeHydrationGeneration = _modelSelectorHydration.begin();
      hydrationGeneration = activeHydrationGeneration;
      final presentationId = const Uuid().v4();
      // The chat and account a pick made in this sheet is for, fixed as the
      // sheet opens: the native sheet outlives a chat or account switch.
      final reasoningPickTarget = captureOpenWebUiReasoningPickTarget(_ref);
      final result = bridge.presentModelSelector(
        presentationId: presentationId,
        title: title,
        selectedModelId: selectedModelId,
        pinnedModelIds: pinnedModelIds,
        featuredModelIds: <String>[
          ...leadingOptions.map((option) => option.id),
          ...layout.featured.map((model) => model.id),
        ],
        pinTitle: allowsPinning ? l10n?.pin : null,
        unpinTitle: allowsPinning ? l10n?.unpin : null,
        moreModelsTitle: l10n?.moreModels ?? 'More models',
        searchModelsTitle: l10n?.searchModels ?? 'Search models',
        reasoningEffortTitle: l10n?.reasoningEffort ?? 'Effort',
        reasoningEffortValue: effortModel == null || !effortHydrated
            ? kAutomaticReasoningEffort
            : reasoningEffortForModel(_ref.read, effortModel),
        reasoningEffortOptions: effortOptions,
        reasoningEffortLabels: <String, String>{
          kAutomaticReasoningEffort:
              l10n?.ollamaThinkingAutomatic ?? 'Automatic',
          'low': l10n?.reasoningEffortLow ?? 'Low',
          'medium': l10n?.reasoningEffortMedium ?? 'Medium',
          'high': l10n?.reasoningEffortHigh ?? 'High',
          'light': l10n?.reasoningEffortLight ?? 'Light',
          'moderate': l10n?.reasoningEffortModerate ?? 'Moderate',
          'deep': l10n?.reasoningEffortDeep ?? 'Deep',
          'minimal': l10n?.reasoningEffortMinimal ?? 'Minimal',
          'xhigh': l10n?.reasoningEffortExtraHigh ?? 'Extra high',
          'max': l10n?.reasoningEffortMaximum ?? 'Maximum',
          'none': l10n?.reasoningEffortNone ?? 'None',
        },
        allowsCustomReasoningEffort: allowsCustomEffort,
        customReasoningEffortTitle:
            l10n?.customReasoningEffort ?? 'Custom effort',
        customReasoningEffortHint:
            l10n?.customReasoningEffortHint ?? 'Enter effort',
        modelControls: modelControls,
        modelControlDefaultTitle: l10n?.defaultLabel ?? 'Default',
        onModelControlChanged:
            controlModel == null || modelControls.isEmpty || l10n == null
            ? null
            : (key, value) async {
                try {
                  await _ref
                      .read(modelControlChoicesProvider.notifier)
                      .choose(controlModel, key, value);
                } catch (_) {
                  // The row already shows the pick; put back what the
                  // account holds, so the sheet does not claim a setting
                  // that was never saved.
                  await bridge.updateModelSelectorModelControls(
                    presentationId: presentationId,
                    controls: _nativeModelControls(
                      controlModel,
                      _ref.read(modelControlChoicesProvider).asData?.value ??
                          const <String, Map<String, String>>{},
                      l10n,
                    ),
                  );
                  rethrow;
                }
              },
        onTogglePinned: canTogglePinnedModels
            ? (modelId) => _ref
                  .read(personalizationSettingsProvider.notifier)
                  .togglePinnedModel(modelId)
            : null,
        onReasoningEffortChanged: effortModel == null || !effortPolicy.visible
            ? null
            : (value) => selectReasoningEffortForModel(
                _ref,
                effortModel,
                value,
                target: reasoningPickTarget,
              ),
        models: nativePresentationOptions,
        rethrowErrors: rethrowErrors,
      );
      final lateEffortModel = effortHydrated ? null : effortModel;
      final lateEffortHydration = effortHydrated ? null : effortHydration;
      if (lateEffortModel != null && lateEffortHydration != null) {
        unawaited(
          lateEffortHydration
              .then((detail) async {
                if (!detail.canUsePersonalizationFallback ||
                    !context.mounted ||
                    !_modelSelectorHydration.isActive(
                      activeHydrationGeneration,
                    ) ||
                    !identical(_ref.read(apiServiceProvider), api)) {
                  return;
                }
                final hydrated = nativeHydratedServerReasoningEffort(
                  model: lateEffortModel,
                  detail: detail,
                  personalizationEffort: _ref
                      .read(personalizationSettingsProvider)
                      .asData
                      ?.value
                      .reasoningEffort,
                  localEffort: localReasoningEffortForModel(
                    _ref.read,
                    lateEffortModel,
                  ),
                );
                await bridge.updateModelSelectorReasoningEffort(
                  presentationId: presentationId,
                  value: hydrated.value,
                  options: hydrated.policy.options,
                  allowsCustom: hydrated.policy.allowsCustom,
                  onReasoningEffortChanged: hydrated.policy.visible
                      ? (value) => selectReasoningEffortForModel(
                          _ref,
                          lateEffortModel,
                          value,
                          target: reasoningPickTarget,
                        )
                      : null,
                );
              })
              .catchError((Object error, StackTrace stackTrace) {
                DebugLogger.error(
                  'native-model-effort-progressive-hydration-failed',
                  scope: 'native-sheet/model-effort-hydration',
                  error: error,
                  stackTrace: stackTrace,
                );
              }),
        );
      }
      unawaited(
        avatarHydrator
            .hydrateModelOptions(
              api: api,
              options: modelOptions,
              maxWait: const Duration(seconds: 5),
              onProgress: (models) {
                if (_modelSelectorHydration.isActive(
                  activeHydrationGeneration,
                )) {
                  unawaited(
                    bridge.updateModelSelectorModels(
                      avatarHydrator.prepareForNativePresentation(
                        api: api,
                        options: models,
                      ),
                      presentationId: presentationId,
                    ),
                  );
                }
              },
              isActive: () =>
                  context.mounted &&
                  _modelSelectorHydration.isActive(activeHydrationGeneration) &&
                  identical(_ref.read(apiServiceProvider), api),
            )
            .catchError((Object error, StackTrace stackTrace) {
              DebugLogger.error(
                'native-model-avatar-progressive-hydration-failed',
                scope: 'native-sheet/model-avatar-hydration',
                error: error,
                stackTrace: stackTrace,
              );
              return nativePresentationOptions;
            }),
      );
      return await result;
    } finally {
      if (hydrationGeneration != null) {
        _modelSelectorHydration.finish(hydrationGeneration);
      }
      effortSubscription?.close();
      _modelSelectorPresentation.finish();
    }
  }

  /// The rows read their strings from the app's localizations, which switch on
  /// the frame that follows the locale change, so wait for that frame first.
  Future<void> _rehydrateAfterLocaleChange() async {
    try {
      await WidgetsBinding.instance.endOfFrame;
      if (_appearanceDetailPresented) {
        await hydrateDetail(NativeSheetRoutes.appearance);
      }
      await refreshProfileRoot();
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-sheet-locale-rehydrate-failed',
        scope: 'native-sheet/hydration',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> hydrateDetail(String detailId) async {
    final ctx = NavigationService.context;
    if (ctx == null || !ctx.mounted) return;
    final l10n = AppLocalizations.of(ctx);
    if (l10n == null) return;

    if (detailId.startsWith('model-prompt:')) {
      await _hydrateNativeModelPromptDetail(ctx, detailId, l10n);
      return;
    }

    // Another page on screen means the health page is not.
    if (detailId != nativeSocketHealthDetailId) {
      stopFollowing(nativeSocketHealthDetailId);
    }

    for (final module in _ref.read(settingsPageModulesProvider)) {
      if (module.ownsPage(detailId)) {
        await module.hydrate(detailId, l10n);
        return;
      }
    }

    if (detailId.startsWith(nativeLicensePagePrefix)) {
      await _hydrateNativeLicenseDetail(l10n, detailId);
      return;
    }

    switch (detailId) {
      case NativeSheetRoutes.releaseNotesManual:
        await _hydrateNativeReleaseNotesDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.openSourceLicenses:
        await _hydrateNativeLicensesDetail(l10n);
        return;
      case nativeSocketHealthDetailId:
        _followSocketHealth(l10n);
        return;
      case nativeAccountSignOutOfDetailId:
        await _applyNativeDetail(
          readNativeAccountSignOutDetail(_ref.read, l10n),
        );
        return;
      case nativeAccountsDetailId:
        // As they are now: the Direct providers may have been read since the
        // sheet opened, and a pushed page comes back to this one.
        await settleNativeAccountsDetail(_ref.read);
        final accounts = readNativeAccountsDetail(_ref.read, l10n);
        final apple = _ref.read(applePccPlatformSupportedProvider);
        await _surface.applyDetailPatch(
          detailId: nativeAccountsDetailId,
          title: accounts.title,
          items: const [],
          sections: accounts.sections,
          detailSheets: [
            readNativeAccountSignOutDetail(_ref.read, l10n),
            readNativeAddAccountDetail(_ref.read, l10n),
            ...buildHermesAccountsDetails(l10n),
            // The push pages the rows' menus open while push needs the user,
            // those not drawn yet.
            for (final page in readNativePushAttentionPages(_ref.read, l10n))
              if (!_ref.read(settingsPagesProvider).contains(page.id)) page,
            // Each server's page, filled in as it appears.
            for (final serverId in {
              for (final entry
                  in _ref.read(openWebUiAccountsProvider).value ??
                      const <OpenWebUiAccountEntry>[])
                entry.server.id,
            })
              buildNativeLoadingDetail(
                l10n: l10n,
                id:
                    '$nativeServerAddressesPagePrefix'
                    '${Uri.encodeComponent(serverId)}',
                title: l10n.accountsServerAddresses,
              ),
            // Direct's pages and its accounts', and the editor adding one.
            ...directAccountsChildPages(
              l10n,
              profiles:
                  _ref.read(directConnectionProfilesProvider).value ??
                  const [],
              appleOnDevice: apple && _ref.read(appleOnDeviceEnabledProvider),
              applePcc: apple && _ref.read(applePccEnabledProvider),
            ),
          ],
        );
        return;
      case 'password':
        await _hydrateNativePasswordDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.appearance:
      case NativeSheetRoutes.chats:
      case NativeSheetRoutes.dataConnection:
        if (detailId == NativeSheetRoutes.appearance) {
          _appearanceDetailPresented = true;
        }
        await _hydrateNativeSignalStyleSettingsDetails(ctx, l10n);
        return;
      case NativeSheetRoutes.aiMemory:
        await _hydrateNativeAiMemoryDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.voice:
      case NativeSheetRoutes.voiceProvider:
        await _hydrateNativeVoiceDetail(l10n, detailId: detailId);
        return;
      case NativeSheetRoutes.helpAbout:
        await _hydrateNativeAboutDetail(
          ctx,
          l10n,
          detailId: NativeSheetRoutes.helpAbout,
        );
        return;
      case NativeSheetRoutes.about:
        await _hydrateNativeAboutDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.personalization:
        await _hydrateNativePersonalizationDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.notificationSettings:
        await _hydrateNativeNotificationsDetail(l10n);
        return;
      case 'advanced-prompt-overrides':
        await _hydrateNativeAdvancedPromptDetail(ctx, l10n);
        return;
      case 'default-model':
        await _hydrateNativeDefaultModelDetail(ctx, l10n);
        return;
      case 'default-image-generation-model':
        await _hydrateNativeOpenRouterImageGenerationModelDetail(ctx, l10n);
        return;
      case 'memory-manage':
        await _hydrateNativeMemoryManageDetail(ctx, l10n);
        return;
      case 'message-actions':
        await _applyNativeDetail(
          buildNativeMessageActionsDetail(l10n, _ref.read(appSettingsProvider)),
        );
        return;
      case 'quick-pills':
        await _hydrateNativeQuickPillsDetail(ctx, l10n);
        return;
      case 'system-prompt':
        await _hydrateNativeSystemPromptDetail(ctx, l10n);
        return;
      case 'personalization-memory':
        await _hydrateNativeMemoryDetail(ctx, l10n);
        return;
    }
  }

  /// The server's name and version, or null when they can't be read: About
  /// then says so in their rows and keeps the rows that need no server.
  Future<ServerAboutInfo?> _readServerAbout() async {
    try {
      return await _ref.read(serverAboutInfoProvider.future);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-about-server-lookup-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> _hydrateNativeAboutDetail(
    BuildContext context,
    AppLocalizations l10n, {
    String detailId = NativeSheetRoutes.about,
  }) async {
    try {
      // Hermes-only has no Open WebUI server, so skip the server lookup and omit
      // the server name/version rows entirely.
      final hermesOnly = _ref.read(hermesOnlyModeProvider);
      final packageInfo = await _ref.read(packageInfoProvider.future);
      final about = hermesOnly ? null : await _readServerAbout();
      if (!context.mounted) return;

      final appVersionLabel = packageInfo.buildNumber.isEmpty
          ? packageInfo.version
          : '${packageInfo.version} (${packageInfo.buildNumber})';
      final serverName = about?.name ?? l10n.serverInfoUnavailable;
      final serverVersion = about == null
          ? l10n.serverInfoUnavailable
          : about.latestVersion != null &&
                about.latestVersion!.trim().isNotEmpty &&
                about.latestVersion!.trim() != about.version.trim()
          ? '${about.version} · ${l10n.latestVersionLabel}: ${about.latestVersion}'
          : about.version;

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: detailId,
          title: l10n.aboutApp,
          items: buildNativeAboutItems(
            l10n,
            appVersion: appVersionLabel,
            serverName: hermesOnly ? null : serverName,
            serverVersion: hermesOnly ? null : serverVersion,
          ),
        ),
        detailSheets: [
          buildNativeLoadingDetail(
            l10n: l10n,
            id: NativeSheetRoutes.releaseNotesManual,
            title: l10n.releaseNotesTitle,
          ),
          buildNativeLoadingDetail(
            l10n: l10n,
            id: NativeSheetRoutes.openSourceLicenses,
            title: l10n.openSourceLicenses,
          ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-about-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        detailId,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  /// Turns the Change Password page into a note that the server does not
  /// allow it, when the server says so. An allowed change leaves the form
  /// as it is, so nothing typed into it is lost -- unless the page was
  /// forgotten while open (another account took over) and shows a loading
  /// row again: then it gets its form back.
  Future<void> _hydrateNativePasswordDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    // The answer is for the account signed in as the page asked; another
    // account's page is filled in by its own visit.
    final api = _ref.read(apiServiceProvider);
    final userId = _ref.read(currentUserProvider2)?.id;
    var allowed = true;
    try {
      final about = await _ref.read(serverAboutInfoProvider.future);
      allowed = about?.enablePasswordChangeForm ?? true;
    } catch (error, stackTrace) {
      // The form stays; the server refuses a change it does not allow.
      DebugLogger.error(
        'native-password-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
    }
    if (!context.mounted ||
        !identical(_ref.read(apiServiceProvider), api) ||
        _ref.read(currentUserProvider2)?.id != userId) {
      return;
    }
    if (allowed && !_passwordPageIsLoading()) return;
    final page = buildNativePasswordDetail(
      l10n,
      passwordChangeEnabled: allowed,
    );
    // Sent whole, Done and all, to the native sheet and the Flutter pages:
    // a patch keeps the bar actions a page had, so the page a server that
    // refuses changes draws would keep the form's Done, and one opened from
    // a link would never get it.
    await _surface.applyDetail(page);
  }

  /// Whether the Flutter pages hold the Change Password page without its
  /// form: the loading page a forgotten page is drawn as until described.
  bool _passwordPageIsLoading() {
    final page = _ref.read(settingsPagesProvider)['password'];
    if (page == null) return false;
    return ![
      ...page.items,
      for (final section in page.sections) ...section.items,
    ].any((row) => row.id == 'current-password');
  }

  /// Counts the Profile page's fills, so one finishing after a newer one
  /// puts nothing over it.
  int _profileVisits = 0;

  /// Fills in the Profile page the Flutter Settings pages draw. Its editors
  /// save every field, so the page waits on its loading row until the
  /// profile has been read from the server again; when that fails, the copy
  /// the app holds is shown, and with none the page says so. (The native
  /// sheet fills its own Profile page as it opens.)
  Future<void> hydrateFlutterProfileDetail(AppLocalizations l10n) async {
    const pageId = NativeSheetRoutes.profile;
    final user = _ref.read(currentUserProvider2);
    if (user == null) {
      await _patchNativeDetailError(pageId, l10n.unableToLoadProfile);
      return;
    }
    final api = _ref.read(apiServiceProvider);
    // The copy kept from before an earlier refresh that failed counts too,
    // but never one left from another account.
    final held = api == null
        ? _ref.read(accountProfileProvider).value
        : _ref
              .read(accountProfileProvider.notifier)
              .profileOn(api.serverConfig.id);
    final cached = held?.id == user.id ? held : null;
    final visit = ++_profileVisits;
    var refreshed = true;
    try {
      await _ref
          .read(accountProfileProvider.notifier)
          .refresh()
          .timeout(const Duration(seconds: 5));
    } catch (error) {
      refreshed = false;
      DebugLogger.warning(
        'account-profile-refresh-failed',
        scope: 'settings/profile',
        data: {'error': error.toString()},
      );
    }
    // Another account took over meanwhile, or the page opened again: the
    // page is the newer visit's to fill.
    if (visit != _profileVisits ||
        !identical(_ref.read(apiServiceProvider), api) ||
        _ref.read(currentUserProvider2)?.id != user.id) {
      return;
    }
    // `refresh` keeps a failed request in the provider rather than throwing.
    final state = _ref.read(accountProfileProvider);
    final fresh = refreshed && !state.hasError ? state.asData?.value : null;
    final profile = fresh ?? cached;
    if (profile == null) {
      await _patchNativeDetailError(pageId, l10n.unableToLoadProfile);
      return;
    }
    await _applyNativeDetail(
      NativeSheetDetailConfig(
        id: pageId,
        title: nativeProfileTitle(l10n),
        sections: buildNativeProfileDetailSections(
          l10n,
          // The name the profile was just read with, which the Name editor
          // starts from too.
          displayName: profile.name.trim().isNotEmpty
              ? profile.name.trim()
              : deriveUserDisplayName(user, fallback: l10n.userFallbackName),
          accountProfile: profile,
        ),
      ),
    );
  }

  Future<void> _hydrateNativePersonalizationDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final settingsFuture = _ref.read(personalizationSettingsProvider.future);
      final modelsFuture = _ref.read(modelsProvider.future);
      final settings = await settingsFuture;
      final models = await modelsFuture;
      final memoriesPermitted = await _ref.read(
        memoriesPermittedProvider.future,
      );
      if (!context.mounted) return;

      final hasOpenWebUiAccount = _ref.read(openWebUiAccountAvailableProvider);
      final appSettings = _ref.read(appSettingsProvider);
      final openRouterImageGenerationModelItem =
          buildNativeOpenRouterImageGenerationModelItem(
            l10n,
            models: models,
            selectedModelId: appSettings.openRouterImageGenerationModel,
          );
      final defaultModelSubtitle =
          resolveNativeSheetModelName(models, appSettings.defaultModel) ??
          l10n.autoSelectDescription;

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.personalization,
          title: l10n.personalization,
          items: [
            NativeSheetItemConfig(
              id: 'default-model',
              title: l10n.defaultModel,
              subtitle: defaultModelSubtitle,
              sfSymbol: 'wand.and.stars',
            ),
            ?openRouterImageGenerationModelItem,
            NativeSheetItemConfig(
              id: 'system-prompt',
              title: l10n.yourSystemPrompt,
              subtitle: nativeSheetPreviewText(l10n, settings.systemPrompt),
              sfSymbol: 'person.crop.circle.badge.checkmark',
            ),
            if (memoriesPermitted)
              NativeSheetItemConfig(
                id: 'personalization-memory',
                title: l10n.memoryTitle,
                subtitle: settings.memoryEnabled
                    ? l10n.memoryEnabledDescription
                    : l10n.memoryDisabledDescription,
                sfSymbol: 'bookmark',
              ),
            if (hasOpenWebUiAccount)
              NativeSheetItemConfig(
                id: 'advanced-prompt-overrides',
                title: l10n.promptOverridesTitle,
                subtitle: models.isEmpty
                    ? l10n.noAccessibleModelsFound
                    : l10n.accessibleModelsCount(models.length),
                sfSymbol: 'cube.box',
              ),
          ],
        ),
        detailSheets: [
          buildNativeLoadingDetail(
            l10n: l10n,
            id: 'default-model',
            title: l10n.defaultModel,
            subtitle: l10n.autoSelectDescription,
          ),
          if (openRouterImageGenerationModelItem != null)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'default-image-generation-model',
              title: l10n.defaultImageGenerationModel,
              subtitle: l10n.defaultImageGenerationModelDescription,
            ),
          buildNativeLoadingDetail(
            l10n: l10n,
            id: 'system-prompt',
            title: l10n.yourSystemPrompt,
            subtitle: l10n.yourSystemPromptDescription,
          ),
          if (memoriesPermitted)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'personalization-memory',
              title: l10n.memoryTitle,
              subtitle: settings.memoryEnabled
                  ? l10n.memoryEnabledDescription
                  : l10n.memoryDisabledDescription,
            ),
          if (hasOpenWebUiAccount)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'advanced-prompt-overrides',
              title: l10n.promptOverridesTitle,
              subtitle: l10n.advancedPromptOverridesDescription,
            ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-personalization-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.personalization,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeAiMemoryDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final settingsFuture = _ref.read(personalizationSettingsProvider.future);
      final settings = await settingsFuture;
      final memoriesPermitted = await _ref.read(
        memoriesPermittedProvider.future,
      );
      if (!context.mounted) return;

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.aiMemory,
          title: nativeAiMemoryTitle(l10n),
          sections: [
            NativeSheetSectionConfig(
              footer: memoriesPermitted ? l10n.aiMemoryFooter : null,
              items: [
                NativeSheetItemConfig(
                  id: 'system-prompt',
                  title: l10n.yourSystemPrompt,
                  subtitle: nativeSheetPreviewText(l10n, settings.systemPrompt),
                  sfSymbol: 'text.bubble',
                ),
                if (memoriesPermitted)
                  NativeSheetItemConfig(
                    id: 'personalization-memory',
                    title: l10n.memoryTitle,
                    subtitle: settings.memoryEnabled
                        ? l10n.enabled
                        : l10n.disabled,
                    sfSymbol: 'bookmark',
                  ),
              ],
            ),
          ],
        ),
        detailSheets: [
          buildNativeLoadingDetail(
            l10n: l10n,
            id: 'system-prompt',
            title: l10n.yourSystemPrompt,
            subtitle: l10n.yourSystemPromptDescription,
          ),
          if (memoriesPermitted)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'personalization-memory',
              title: l10n.memoryTitle,
              subtitle: settings.memoryEnabled
                  ? l10n.memoryEnabledDescription
                  : l10n.memoryDisabledDescription,
            ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-ai-memory-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.aiMemory,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  /// Whether the Webhook destinations row belongs in the native Notifications
  /// sheet: Advanced is on and the account may use them. The row is the only
  /// thing waiting on the permission lookup, which is bounded so the local
  /// toggles are never held up by a slow server.
  Future<bool> _showNativeNotificationTargets() async {
    if (!_ref.read(appSettingsProvider).advancedFeaturesEnabled) return false;
    try {
      await Future.wait<Object?>([
        _ref.read(userPermissionsProvider.future),
        _ref.read(backendConfigProvider.future),
      ]).timeout(const Duration(seconds: 2));
    } catch (_) {
      // An unread permission leaves the row out; the toggles still show.
    }
    return _ref.read(notificationTargetsAvailableProvider);
  }

  /// How many webhook destinations the account has, or null when the list
  /// could not be read in time; the row then shows no count.
  Future<int?> _nativeNotificationTargetsCount() async {
    try {
      final data = await readNotificationTargets(
        _ref,
        patience: const Duration(seconds: 2),
      );
      return data.targets.length;
    } catch (_) {
      return null;
    }
  }

  /// The toggle groups of the native Notifications sheet. They read only
  /// local settings.
  List<NativeSheetSectionConfig> _nativeNotificationToggleSections(
    AppLocalizations l10n,
  ) {
    final s = _ref.read(appSettingsProvider);
    final masterItem = NativeSheetItemConfig(
      id: 'notifications-enabled',
      title: l10n.notificationsEnabledTitle,
      sfSymbol: 'bell',
      kind: NativeSheetItemKind.toggle,
      value: s.notificationsEnabled,
    );
    final masterSection = NativeSheetSectionConfig(
      footer: l10n.notificationsEnabledDescription,
      items: [
        masterItem,
        // Android lets each kind of notification be turned off in its own
        // settings; iOS keeps one switch per app there, so it has no row.
        if (defaultTargetPlatform == TargetPlatform.android)
          NativeSheetItemConfig(
            id: nativeNotificationSystemSettingsId,
            title: l10n.notificationSystemSettingsTitle,
            subtitle: l10n.notificationSystemSettingsDescription,
            sfSymbol: 'gearshape.2',
            showsDisclosure: true,
          ),
      ],
    );
    // Push is its own switch, with its keys and how it stays private: it
    // stays, so it can be turned off with the rest.
    final pushSections = buildNativePushSections(
      l10n,
      _ref.read(pushStateIfUsedProvider),
      android: defaultTargetPlatform == TargetPlatform.android,
      advanced: s.advancedFeaturesEnabled,
      distributors: _pushDistributors,
      distributorsFailed: _pushDistributorsFailed,
    );
    // With notifications off the rest cannot do anything, so it is not
    // shown, as Settings hides an app's alert options until they are
    // allowed. Turning them on redraws the page with every option.
    if (!s.notificationsEnabled) return [masterSection, ...pushSections];
    final deliveryItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-in-app-banner',
        title: l10n.notificationInAppBannerTitle,
        subtitle: l10n.notificationInAppBannerDescription,
        sfSymbol: 'rectangle.topthird.inset.filled',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationInAppBanner,
      ),
      NativeSheetItemConfig(
        id: 'notification-system',
        title: l10n.notificationSystemTitle,
        subtitle: l10n.notificationSystemDescription,
        sfSymbol: 'bell.badge',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationSystem,
      ),
    ];
    final soundItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-sound',
        title: l10n.notificationSoundTitle,
        subtitle: l10n.notificationSoundDescription,
        sfSymbol: 'speaker.wave.2',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationSound,
      ),
      NativeSheetItemConfig(
        id: 'notification-sound-always',
        title: l10n.notificationSoundAlwaysTitle,
        subtitle: !s.notificationSound
            ? l10n.notificationRequiresSound
            : l10n.notificationSoundAlwaysDescription,
        sfSymbol: 'speaker.wave.3',
        kind: s.notificationSound
            ? NativeSheetItemKind.toggle
            : NativeSheetItemKind.info,
        value: s.notificationSoundAlways,
      ),
    ];
    final contentItems = <NativeSheetItemConfig>[
      NativeSheetItemConfig(
        id: 'notification-chat',
        title: l10n.notificationChatTitle,
        subtitle: l10n.notificationChatDescription,
        sfSymbol: 'bubble.left.and.bubble.right',
        kind: NativeSheetItemKind.toggle,
        value: s.notificationChatEnabled,
      ),
      // Channels are Open WebUI's; without an account there are none.
      if (_ref.read(openWebUiAccountAvailableProvider))
        NativeSheetItemConfig(
          id: 'notification-channel',
          title: l10n.notificationChannelTitle,
          subtitle: l10n.notificationChannelDescription,
          sfSymbol: 'number',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationChannelEnabled,
        ),
      NativeSheetItemConfig(
        id: 'notification-scheduled',
        title: l10n.notificationScheduledTitle,
        subtitle: l10n.notificationScheduledDescription,
        sfSymbol: 'clock',
        kind: s.notificationsEnabled
            ? NativeSheetItemKind.toggle
            : NativeSheetItemKind.info,
        value: s.notificationScheduledEnabled,
      ),
      // Reminders of the Open WebUI calendar, shown where the account can use
      // the calendar.
      if (_ref.read(calendarAvailableProvider))
        NativeSheetItemConfig(
          id: 'notification-calendar',
          title: l10n.notificationCalendarTitle,
          subtitle: l10n.notificationCalendarDescription,
          sfSymbol: 'calendar',
          kind: NativeSheetItemKind.toggle,
          value: s.notificationCalendarEnabled,
        ),
      // Offered, never asked.
      if (_offersExactTiming(s) &&
          _ref.read(localNotificationServiceProvider).exactRemindersAllowed ==
              false)
        NativeSheetItemConfig(
          id: nativeNotificationCalendarExactId,
          title: l10n.notificationCalendarExactTitle,
          subtitle: l10n.notificationCalendarExactDescription,
          sfSymbol: 'clock',
          showsDisclosure: true,
        ),
    ];
    return [
      masterSection,
      ...pushSections,
      NativeSheetSectionConfig(items: deliveryItems),
      NativeSheetSectionConfig(items: soundItems),
      NativeSheetSectionConfig(items: contentItems),
    ];
  }

  /// Whether the page has a place for the Exact Timing row: Android delivers
  /// calendar reminders on the minute only with "Alarms & reminders", which
  /// is off for new installs since Android 14.
  bool _offersExactTiming(AppSettings s) =>
      defaultTargetPlatform == TargetPlatform.android &&
      s.notificationsEnabled &&
      s.notificationCalendarEnabled &&
      _ref.read(calendarAvailableProvider);

  /// Asks whether calendar reminders can fire on the minute, where the page
  /// would offer Exact Timing. A reminder sync asks only once it has read the
  /// agenda, and the answer can change in Android's settings at any time.
  /// Returns whether it asked: a sync can also learn the answer while the
  /// first page is drawn, so the page is drawn again from what is known now.
  Future<bool> _readExactReminders() async {
    if (!_offersExactTiming(_ref.read(appSettingsProvider))) return false;
    await _ref
        .read(localNotificationServiceProvider)
        .canScheduleExactReminders();
    return true;
  }

  /// Shows the local toggles at once, then adds the Webhook destinations group
  /// once the bounded permission and list reads settle.
  Future<void> _hydrateNativeNotificationsDetail(AppLocalizations l10n) async {
    final generation = _notificationsHydration.begin();
    try {
      final api = _ref.read(apiServiceProvider);
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.notificationSettings,
          title: l10n.notificationsTitle,
          sections: _nativeNotificationToggleSections(l10n),
        ),
        detailSheets: _nativePushDetailSheets(l10n),
      );
      final distributorsRead = await _readPushDistributors();
      final exactRead = await _readExactReminders();
      if ((distributorsRead || exactRead) &&
          _notificationsHydration.isActive(generation)) {
        await _applyNativeDetail(
          NativeSheetDetailConfig(
            id: NativeSheetRoutes.notificationSettings,
            title: l10n.notificationsTitle,
            sections: _nativeNotificationToggleSections(l10n),
          ),
          detailSheets: _nativePushDetailSheets(l10n),
        );
      }
      if (!await _showNativeNotificationTargets()) return;
      final count = await _nativeNotificationTargetsCount();
      // A newer opening of this page, or another account, owns it now.
      if (!_notificationsHydration.isActive(generation) ||
          !identical(_ref.read(apiServiceProvider), api) ||
          !_ref.read(notificationTargetsAvailableProvider)) {
        return;
      }
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.notificationSettings,
          title: l10n.notificationsTitle,
          sections: [
            // Rebuilt, so a toggle flipped while the count loaded shows as is.
            ..._nativeNotificationToggleSections(l10n),
            buildNativeNotificationTargetsSection(l10n, count: count),
          ],
        ),
        detailSheets: [
          ..._nativePushDetailSheets(l10n),
          buildNativeLoadingDetail(
            l10n: l10n,
            id: webhookListPageId,
            title: l10n.notificationTargetsTitle,
          ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-notifications-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.notificationSettings,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  /// The UnifiedPush distributors on this device, once read: Android's
  /// Advanced delivery options list them.
  List<String>? _pushDistributors;

  /// Whether the last read of the distributors failed with none read
  /// before, so the page says so rather than waiting.
  bool _pushDistributorsFailed = false;

  /// Reads the distributors where Android's Advanced delivery options show
  /// them. Returns whether it read them.
  Future<bool> _readPushDistributors() async {
    if (defaultTargetPlatform != TargetPlatform.android ||
        !_ref.read(appSettingsProvider).advancedFeaturesEnabled ||
        !(_ref.read(pushStateIfUsedProvider)?.enabled ?? false)) {
      return false;
    }
    // Read on every visit: one installed from the link on this page shows
    // when it is opened again. A read that fails keeps the last list.
    try {
      _pushDistributors = await _ref
          .read(pushCoordinatorProvider.notifier)
          .distributors(throwOnFailure: true);
      _pushDistributorsFailed = false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'push-distributors-read-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      // With a list read before, the page keeps it; with none, the page
      // stops waiting and says the read failed.
      _pushDistributorsFailed = _pushDistributors == null;
      return _pushDistributorsFailed;
    }
    return true;
  }

  /// The distributors as last read, for a delivery change to choose from.
  List<String>? get pushDistributors => _pushDistributors;

  /// The pages the Notifications page's push rows open: "How Push Stays
  /// Private", and while push is on, the targets list and each target's
  /// page.
  List<NativeSheetDetailConfig> _nativePushDetailSheets(
    AppLocalizations l10n,
  ) {
    final push = _ref.read(pushStateIfUsedProvider);
    final known = _ref.read(settingsPagesProvider);
    return [
      buildPushPrivacyPage(l10n),
      if (push != null && push.enabled) ...[
        _nativePushTargetsDetail(l10n, push),
        // A target's page already drawn keeps what it shows.
        for (final page in pushTargetChildPages(l10n, push))
          if (!known.contains(page.id)) page,
      ],
    ];
  }

  NativeSheetDetailConfig _nativePushTargetsDetail(
    AppLocalizations l10n,
    PushState push,
  ) {
    final accounts = {
      for (final entry
          in _ref.read(openWebUiAccountsProvider).asData?.value ??
              const <OpenWebUiAccountEntry>[])
        entry.id: entry,
    };
    return buildNativePushTargetsDetail(
      l10n,
      push,
      titleOf: (target) => pushTargetTitle(l10n, target, accounts),
    );
  }

  /// The Voice pages, with [detailId] as the one patched: iOS redraws only
  /// the page a patch is for, so the page on screen must be that one.
  ///
  /// The Voice provider page shows no speech voices, so it is patched alone
  /// and at once: waiting for the voices would let the patch land over text
  /// the user is typing. The Voice page redraws itself when it reappears.
  Future<void> _hydrateNativeVoiceDetail(
    AppLocalizations l10n, {
    required String detailId,
  }) async {
    final appSettings = _ref.read(appSettingsProvider);
    final providerOnly = detailId == NativeSheetRoutes.voiceProvider;
    var ttsVoices = const <Map<String, dynamic>>[];
    if (!providerOnly) {
      ttsVoices = await _loadNativeTtsVoices(appSettings);
    }
    final nativeAudio = buildNativeAudioSheetParts(
      l10n,
      appSettings,
      ttsVoices: ttsVoices,
      voiceProviderCandidates:
          (_ref.read(directConnectionProfilesProvider).value ?? const [])
              .where(canBeVoiceProvider)
              .toList(growable: false),
      serverOffersVoiceChoice:
          _ref.read(serverSpeechProviderProvider)?.offersVoiceChoice ?? false,
      // The provider's page shows no engines.
      availability: providerOnly
          ? const NativeVoiceEngineAvailability()
          : readNativeVoiceEngineAvailability(_ref.read),
    );
    if (providerOnly) {
      await _applyNativeDetail(nativeAudio.voiceProviderDetail);
      return;
    }
    final pages = [
      NativeSheetDetailConfig(
        id: NativeSheetRoutes.voice,
        title: l10n.voice,
        discardPrompt: nativeDiscardPrompt(l10n),
        sections: nativeAudio.mainSections,
      ),
      nativeAudio.voicePickerDetail,
      nativeAudio.voiceProviderDetail,
    ];
    final patched = pages.firstWhere(
      (page) => page.id == detailId,
      orElse: () => pages.first,
    );
    await _applyNativeDetail(
      patched,
      detailSheets: [
        for (final page in pages)
          if (page.id != patched.id) page,
      ],
    );
  }

  Future<List<Map<String, dynamic>>> _loadNativeTtsVoices(
    AppSettings appSettings,
  ) async {
    try {
      final ttsService = _ref.read(textToSpeechServiceProvider);
      await ttsService.updateSettings(engine: appSettings.ttsEngine);
      return await ttsService.getAvailableVoices();
    } catch (error, stackTrace) {
      DebugLogger.warning(
        'native-tts-voices-load-failed',
        scope: 'native-sheet',
        data: {'error': error, 'stackTrace': stackTrace},
      );
      return const <Map<String, dynamic>>[];
    }
  }

  Future<void> _applyNativeAppearanceDetail(AppLocalizations l10n) async {
    try {
      final themeMode = _ref.read(appThemeModeProvider);
      final activePalette = _ref.read(appThemePaletteProvider);
      final appSettings = _ref.read(appSettingsProvider);
      // How the app looks. The colour scheme leads as preview tiles, as
      // Display & Brightness shows Light and Dark, each painted in the
      // palette in use; the palette and citation shading follow, then the
      // sidebar. Its language is a row of the Settings root. A toggle that
      // needs explaining is explained in its group's footer, as Settings
      // does, rather than in a second line under its title.
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.appearance,
          title: nativeAppearanceTitle(l10n),
          sections: [
            NativeSheetSectionConfig(
              items: [
                NativeSheetItemConfig(
                  id: 'theme-light',
                  title: l10n.colorScheme,
                  sfSymbol: 'circle.lefthalf.filled',
                  kind: NativeSheetItemKind.appearanceTiles,
                  value: themeMode.name,
                  options: [
                    NativeSheetOptionConfig(
                      id: 'system',
                      label: l10n.system,
                      swatches: nativeSchemePreviewSwatches(
                        activePalette.light,
                      ),
                      darkSwatches: nativeSchemePreviewSwatches(
                        activePalette.dark,
                      ),
                    ),
                    NativeSheetOptionConfig(
                      id: 'light',
                      label: l10n.themeLight,
                      swatches: nativeSchemePreviewSwatches(
                        activePalette.light,
                      ),
                    ),
                    NativeSheetOptionConfig(
                      id: 'dark',
                      label: l10n.themeDark,
                      swatches: nativeSchemePreviewSwatches(activePalette.dark),
                    ),
                  ],
                ),
              ],
            ),
            NativeSheetSectionConfig(
              footer: l10n.citationBackgroundDescription,
              items: [
                NativeSheetItemConfig(
                  id: 'theme-palette',
                  title: l10n.themePalette,
                  sfSymbol: 'paintpalette',
                  kind: NativeSheetItemKind.searchablePicker,
                  value: activePalette.id,
                  options: [
                    for (final theme in TweakcnThemes.all)
                      NativeSheetOptionConfig(
                        id: theme.id,
                        label: theme.label(l10n),
                        swatches: nativePaletteSwatches(theme.light),
                        darkSwatches: nativePaletteSwatches(theme.dark),
                      ),
                  ],
                ),
                NativeSheetItemConfig(
                  id: nativeCitationBackgroundId,
                  title: l10n.citationBackground,
                  sfSymbol: 'quote.bubble',
                  kind: NativeSheetItemKind.toggle,
                  value: appSettings.citationBackground,
                ),
              ],
            ),
            NativeSheetSectionConfig(
              footer: l10n.slidingSidebarDescription,
              items: [
                NativeSheetItemConfig(
                  id: nativeSlidingSidebarId,
                  title: l10n.slidingSidebar,
                  sfSymbol: 'sidebar.left',
                  kind: NativeSheetItemKind.toggle,
                  value: appSettings.slidingSidebarEnabled,
                ),
              ],
            ),
          ],
        ),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-appearance-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.appearance,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeSignalStyleSettingsDetails(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    // Appearance reads only local settings, so it is applied before anything
    // that waits on the server, and a failed models or tools request cannot
    // replace it with an error row.
    await _applyNativeAppearanceDetail(l10n);
    try {
      final hasOpenWebUiAccount = _ref.read(openWebUiAccountAvailableProvider);
      final modelsFuture = _ref.read(modelsProvider.future);
      final models = await modelsFuture;
      final tools = hasOpenWebUiAccount
          ? await _ref.read(toolsListProvider.future)
          : const <Tool>[];
      if (!context.mounted) return;

      final appSettings = _ref.read(appSettingsProvider);
      final openRouterImageGenerationModelItem =
          buildNativeOpenRouterImageGenerationModelItem(
            l10n,
            models: models,
            selectedModelId: appSettings.openRouterImageGenerationModel,
          );
      final transportAvail = _ref.read(socketTransportOptionsProvider);
      final selectedModel = _ref.read(selectedModelProvider);
      final socketService = _ref.read(socketServiceProvider);

      var effectiveTransport = appSettings.socketTransportMode;
      if (!transportAvail.allowPolling && effectiveTransport == 'polling') {
        effectiveTransport = 'ws';
      } else if (!transportAvail.allowWebsocketOnly &&
          effectiveTransport == 'ws') {
        effectiveTransport = 'polling';
      }
      final transportLabel = effectiveTransport == 'polling'
          ? l10n.transportModePolling
          : l10n.transportModeWs;
      final filters = selectedModel?.filters ?? const [];
      final selectedQuickPills = availableQuickPills(
        appSettings.quickPills,
        quickPillCandidates(tools: tools, filters: filters),
      );
      final quickActionsTitle = nativeQuickActionsTitle(l10n);
      final quickPillsSubtitle = l10n.quickActionsSelectedCount(
        selectedQuickPills.length,
      );
      final defaultModelSubtitle =
          resolveNativeSheetModelName(models, appSettings.defaultModel) ??
          l10n.autoSelect;
      final modelItems = <NativeSheetItemConfig>[
        NativeSheetItemConfig(
          id: 'default-model',
          title: l10n.defaultModel,
          subtitle: defaultModelSubtitle,
          sfSymbol: 'wand.and.stars',
        ),
        ?openRouterImageGenerationModelItem,
        if (hasOpenWebUiAccount)
          NativeSheetItemConfig(
            id: 'quick-pills',
            title: quickActionsTitle,
            subtitle: quickPillsSubtitle,
            sfSymbol: 'bolt',
          ),
        _nativeMessageActionsItem(l10n),
      ];
      final promptOverridesItem = hasOpenWebUiAccount
          ? NativeSheetItemConfig(
              id: 'advanced-prompt-overrides',
              title: l10n.promptOverridesTitle,
              subtitle: l10n.advancedPromptOverridesDescription,
              sfSymbol: 'cube.box',
            )
          : null;
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.chats,
          title: nativeChatsTitle(l10n),
          sections: [
            NativeSheetSectionConfig(items: modelItems),
            ..._nativeChatBehaviorSections(l10n, appSettings),
            if (promptOverridesItem != null)
              NativeSheetSectionConfig(items: [promptOverridesItem]),
            // Advanced stays last and on its own, as on the Flutter page: it
            // changes what the rest of the app shows, not how chats behave.
            _nativeChatAdvancedSection(l10n, appSettings),
          ],
        ),
        detailSheets: [
          buildNativeMessageActionsDetail(l10n, appSettings),
          buildNativeLoadingDetail(
            l10n: l10n,
            id: 'default-model',
            title: l10n.defaultModel,
            subtitle: l10n.autoSelectDescription,
          ),
          if (openRouterImageGenerationModelItem != null)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'default-image-generation-model',
              title: l10n.defaultImageGenerationModel,
              subtitle: l10n.defaultImageGenerationModelDescription,
            ),
          if (hasOpenWebUiAccount)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'quick-pills',
              title: quickActionsTitle,
              subtitle: quickPillsSubtitle,
            ),
          if (hasOpenWebUiAccount)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'advanced-prompt-overrides',
              title: l10n.promptOverridesTitle,
              subtitle: l10n.advancedPromptOverridesDescription,
            ),
        ],
      );

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.dataConnection,
          title: nativeDataConnectionTitle(l10n),
          items: [
            if (transportAvail.allowPolling &&
                transportAvail.allowWebsocketOnly)
              // The row's menu shows the mode in use; a subtitle would
              // only repeat it.
              NativeSheetItemConfig(
                id: 'transport-mode',
                title: l10n.transportMode,
                sfSymbol: 'network',
                kind: NativeSheetItemKind.segment,
                value: effectiveTransport == 'ws' ? 'ws' : 'polling',
                options: [
                  NativeSheetOptionConfig(
                    id: 'polling',
                    label: l10n.transportModePolling,
                  ),
                  NativeSheetOptionConfig(
                    id: 'ws',
                    label: l10n.transportModeWs,
                  ),
                ],
              )
            else
              NativeSheetItemConfig(
                id: 'transport-fixed',
                title: l10n.transportMode,
                subtitle: transportLabel,
                sfSymbol: 'network',
                kind: NativeSheetItemKind.info,
              ),
            if (socketService != null)
              NativeSheetItemConfig(
                id: nativeSocketHealthDetailId,
                title: l10n.connectionHealth,
                subtitle: nativeSocketHealthSummary(
                  l10n,
                  socketService.currentHealth,
                ),
                sfSymbol: 'waveform.path.ecg',
              ),
          ],
        ),
        detailSheets: [
          if (socketService != null)
            NativeSheetDetailConfig(
              id: nativeSocketHealthDetailId,
              title: l10n.connectionHealth,
              subtitle: nativeSocketHealthSummary(
                l10n,
                socketService.currentHealth,
              ),
              items: nativeSocketHealthItems(l10n, socketService.currentHealth),
            ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-signal-style-settings-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      // The behavior rows read only local settings, so they stay next to the
      // error instead of being replaced by it.
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.chats,
          title: nativeChatsTitle(l10n),
          sections: [
            NativeSheetSectionConfig(items: [_nativeMessageActionsItem(l10n)]),
            ..._nativeChatBehaviorSections(
              l10n,
              _ref.read(appSettingsProvider),
            ),
            NativeSheetSectionConfig(
              items: [
                NativeSheetItemConfig(
                  id: '${NativeSheetRoutes.chats}-error',
                  title: l10n.unableToLoadOpenWebuiSettings,
                  sfSymbol: 'exclamationmark.triangle',
                  kind: NativeSheetItemKind.info,
                ),
              ],
            ),
            _nativeChatAdvancedSection(l10n, _ref.read(appSettingsProvider)),
          ],
        ),
        detailSheets: [
          buildNativeMessageActionsDetail(l10n, _ref.read(appSettingsProvider)),
        ],
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.dataConnection,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  // Chats and every page under it (Message Actions, Quick Actions, Default
  // Model, Default Image Generation Model, Prompt Overrides and each model's
  // prompt) are described a second time by the core
  // (`conduit_core/features/settings_pages`), which is to replace this
  // description (docs/parity/flutter.md). Until it does, a row changed here
  // or in `native_sheet_utils.dart` is changed there too.

  /// The Message actions row: a page of its own, which explains itself.
  NativeSheetItemConfig _nativeMessageActionsItem(AppLocalizations l10n) =>
      NativeSheetItemConfig(
        id: 'message-actions',
        title: l10n.messageActionsTitle,
        sfSymbol: 'ellipsis.circle',
      );

  /// The Chats page's toggles: how the message field behaves, then how
  /// chats and replies behave (the Computer viewer leading). They read only
  /// local settings.
  List<NativeSheetSectionConfig> _nativeChatBehaviorSections(
    AppLocalizations l10n,
    AppSettings appSettings,
  ) {
    return [
      NativeSheetSectionConfig(
        items: [
          NativeSheetItemConfig(
            id: 'send-on-enter',
            title: l10n.sendOnEnter,
            subtitle: l10n.sendOnEnterDescription,
            sfSymbol: 'paperplane',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.sendOnEnter,
          ),
          // A button in the message field, so it sits with the other
          // message field setting rather than under Appearance.
          NativeSheetItemConfig(
            id: 'composer-notes-button',
            title: l10n.showComposerNotesButton,
            subtitle: l10n.showComposerNotesButtonDescription,
            sfSymbol: 'note.text.badge.plus',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.showComposerNotesButton,
          ),
          NativeSheetItemConfig(
            id: 'composer-model-name',
            title: l10n.showModelNameInComposer,
            subtitle: l10n.showModelNameInComposerDescription,
            sfSymbol: 'text.cursor',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.showModelNameInComposer,
          ),
        ],
      ),
      NativeSheetSectionConfig(
        items: [
          NativeSheetItemConfig(
            id: 'computer-enabled',
            title: l10n.computerTitle,
            subtitle: l10n.computerEnabledDescription,
            sfSymbol: 'display',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.computerEnabled,
          ),
          NativeSheetItemConfig(
            id: 'temporary-chat-default',
            title: l10n.temporaryChatByDefault,
            subtitle: l10n.temporaryChatByDefaultDescription,
            sfSymbol: 'clock.arrow.circlepath',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.temporaryChatByDefault,
          ),
          NativeSheetItemConfig(
            id: nativeCitationShowTitlesId,
            title: l10n.citationShowTitles,
            subtitle: l10n.citationShowTitlesDescription,
            sfSymbol: 'link',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.citationShowTitles,
          ),
          // How a streaming reply feels, so it belongs with chats, not with
          // the connection it streams over.
          NativeSheetItemConfig(
            id: 'disable-haptics-streaming',
            title: l10n.disableHapticsWhileStreaming,
            subtitle: l10n.disableHapticsWhileStreamingDescription,
            sfSymbol: 'waveform.path',
            kind: NativeSheetItemKind.toggle,
            value: appSettings.disableHapticsWhileStreaming,
          ),
        ],
      ),
      // Only Android lets Conduit be the default assistant.
      if (defaultTargetPlatform == TargetPlatform.android)
        NativeSheetSectionConfig(
          footer: l10n.androidAssistantDescription,
          items: [
            NativeSheetItemConfig(
              id: nativeAndroidAssistantTriggerId,
              title: l10n.androidAssistantTitle,
              sfSymbol: 'sparkles',
              kind: NativeSheetItemKind.segment,
              value: appSettings.androidAssistantTrigger.name,
              options: [
                NativeSheetOptionConfig(
                  id: AndroidAssistantTrigger.overlay.name,
                  label: l10n.androidAssistantOverlayOption,
                ),
                NativeSheetOptionConfig(
                  id: AndroidAssistantTrigger.newChat.name,
                  label: l10n.androidAssistantNewChatOption,
                ),
                NativeSheetOptionConfig(
                  id: AndroidAssistantTrigger.voiceCall.name,
                  label: l10n.androidAssistantVoiceCallOption,
                ),
              ],
            ),
          ],
        ),
    ];
  }

  /// The Advanced group of the native Chats page: the toggle alone, with a
  /// footer that says what it reveals.
  NativeSheetSectionConfig _nativeChatAdvancedSection(
    AppLocalizations l10n,
    AppSettings appSettings,
  ) {
    return NativeSheetSectionConfig(
      footer: l10n.advancedFeaturesFooter,
      items: [
        NativeSheetItemConfig(
          id: nativeAdvancedFeaturesId,
          title: l10n.advancedFeatures,
          subtitle: l10n.advancedFeaturesDescription,
          sfSymbol: 'gearshape.2',
          kind: NativeSheetItemKind.toggle,
          value: appSettings.advancedFeaturesEnabled,
        ),
      ],
    );
  }

  Future<void> _hydrateNativeDefaultModelDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final models = await _ref.read(modelsProvider.future);
      if (!context.mounted) return;
      final appSettings = _ref.read(appSettingsProvider);
      await _applyNativeDetail(
        buildNativeDefaultModelDetail(
          l10n,
          models: models,
          selectedModelId: appSettings.defaultModel,
        ),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-default-model-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError('default-model', l10n.failedToLoadModels);
    }
  }

  Future<void> _hydrateNativeOpenRouterImageGenerationModelDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    final value =
        _ref.read(appSettingsProvider).openRouterImageGenerationModel ?? '';
    if (!context.mounted) return;
    await _applyNativeDetail(
      buildNativeOpenRouterImageGenerationModelDetail(l10n, value: value),
    );
  }

  Future<void> _hydrateNativeAdvancedPromptDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final models = await _ref.read(modelsProvider.future);
      if (!context.mounted) return;
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: 'advanced-prompt-overrides',
          title: l10n.promptOverridesTitle,
          subtitle: models.isEmpty
              ? l10n.noAccessibleModelsFound
              : l10n.accessibleModelsCount(models.length),
          items: models.isEmpty
              ? [
                  NativeSheetItemConfig(
                    id: 'advanced-prompt-empty',
                    title: l10n.noAccessibleModelsFound,
                    sfSymbol: 'exclamationmark.triangle',
                    kind: NativeSheetItemKind.info,
                  ),
                ]
              : [
                  for (final model in models)
                    NativeSheetItemConfig(
                      id: 'model-prompt:${Uri.encodeComponent(model.id)}',
                      title: model.name,
                      sfSymbol: 'cpu',
                    ),
                ],
        ),
        detailSheets: buildNativeModelPromptLoadingDetails(l10n, models),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-advanced-prompt-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        'advanced-prompt-overrides',
        l10n.unableToLoadModels,
      );
    }
  }

  Future<void> _hydrateNativeSystemPromptDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final settings = await _ref.read(personalizationSettingsProvider.future);
      if (!context.mounted) return;
      await _applyNativeDetail(
        buildNativeSystemPromptDetail(l10n, value: settings.systemPrompt ?? ''),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-system-prompt-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        'system-prompt',
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeMemoryDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    // Held while the page waits: Riverpod retries a failed read only while
    // something listens, and the page would otherwise wait for it forever.
    final listening = [
      _ref.listen(personalizationSettingsProvider, (_, _) {}),
      _ref.listen(userMemoriesProvider, (_, _) {}),
    ];
    try {
      // What could not be read is read again each time the page opens.
      if (_ref.read(personalizationSettingsProvider).hasError) {
        _ref.invalidate(personalizationSettingsProvider);
      }
      if (_ref.read(userMemoriesProvider).hasError) {
        _ref.invalidate(userMemoriesProvider);
      }
      final (settings, memories) = await (
        _ref.read(personalizationSettingsProvider.future),
        _ref
            .read(userMemoriesProvider.future)
            .then<List<ServerMemory>?>((memories) => memories)
            .onError<ServerMemoriesOffException>((_, _) => null),
      ).wait;
      if (!context.mounted) return;
      if (!await _ref.read(memoriesPermittedProvider.future)) {
        await _patchNativeDetailError(
          'personalization-memory',
          l10n.unableToLoadOpenWebuiSettings,
        );
        return;
      }

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: 'personalization-memory',
          title: l10n.memoryTitle,
          subtitle: settings.memoryEnabled
              ? l10n.memoryEnabledDescription
              : l10n.memoryDisabledDescription,
          items: [
            NativeSheetItemConfig(
              id: 'memory-enabled',
              title: l10n.memoryTitle,
              subtitle: settings.memoryEnabled
                  ? l10n.memoryEnabledDescription
                  : l10n.memoryDisabledDescription,
              sfSymbol: 'bookmark',
              kind: NativeSheetItemKind.toggle,
              value: settings.memoryEnabled,
            ),
            if (memories == null)
              NativeSheetItemConfig(
                id: 'memory-server-off',
                title: l10n.memoryServerOff,
                sfSymbol: 'info.circle',
                kind: NativeSheetItemKind.info,
              )
            else
              NativeSheetItemConfig(
                id: 'memory-manage',
                title: l10n.manageMemories,
                subtitle: l10n.savedMemoriesCount(memories.length),
                sfSymbol: 'rectangle.stack',
              ),
          ],
        ),
        detailSheets: [
          if (memories != null)
            buildNativeLoadingDetail(
              l10n: l10n,
              id: 'memory-manage',
              title: l10n.manageMemories,
              subtitle: l10n.savedMemoriesCount(memories.length),
            ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-memory-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        'personalization-memory',
        l10n.unableToLoadOpenWebuiSettings,
        actions: [
          NativeSheetItemConfig(
            id: nativeMemoryRetryId,
            title: l10n.retry,
            sfSymbol: 'arrow.clockwise',
            accent: true,
            showsDisclosure: false,
          ),
        ],
      );
    } finally {
      for (final subscription in listening) {
        subscription.close();
      }
    }
  }

  Future<void> _hydrateNativeMemoryManageDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final notifier = _ref.read(userMemoriesProvider.notifier);
      // The list is built for the account that is signed in as it loads. If
      // another one has taken over by the time it arrives, the list is not
      // shown.
      final owner = notifier.captureOwner();
      final memories = await _ref.read(userMemoriesProvider.future);
      final permitted = await _ref.read(memoriesPermittedProvider.future);
      if (!context.mounted) return;
      if (owner == null || !notifier.isCurrentOwner(owner) || !permitted) {
        _memoryOwner = null;
        await _patchNativeDetailError(
          'memory-manage',
          l10n.unableToLoadOpenWebuiSettings,
        );
        return;
      }
      _memoryOwner = owner;
      final advanced = _ref.read(appSettingsProvider).advancedFeaturesEnabled;

      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: 'memory-manage',
          title: l10n.manageMemories,
          subtitle: l10n.savedMemoriesCount(memories.length),
          items: [
            buildNativeMemoryAddItem(l10n),
            if (memories.isEmpty)
              NativeSheetItemConfig(
                id: 'memory-empty-info',
                title: l10n.noMemoriesSaved,
                sfSymbol: 'note.text',
                kind: NativeSheetItemKind.info,
              )
            else ...[
              for (final memory in memories)
                NativeSheetItemConfig(
                  id: 'memory-edit:${Uri.encodeComponent(memory.id)}',
                  title: truncateNativeSheetMemory(memory.content),
                  subtitle: nativeSheetMemoryUpdatedSubtitle(l10n, memory),
                  sfSymbol: 'quote.bubble',
                ),
              NativeSheetItemConfig(
                id: 'memory-clear-all',
                title: l10n.clearAllMemories,
                subtitle: l10n.clearAllMemoriesDescription,
                sfSymbol: 'clear',
                destructive: true,
              ),
            ],
          ],
        ),
        detailSheets: [
          buildNativeMemoryAddDetail(l10n, advanced: advanced),
          ...buildNativeMemoryEditDetails(l10n, memories, advanced: advanced),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-memory-manage-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        'memory-manage',
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeQuickPillsDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final tools = await _ref.read(toolsListProvider.future);
      if (!context.mounted) return;
      final quickActionsTitle = nativeQuickActionsTitle(l10n);
      final appSettings = _ref.read(appSettingsProvider);
      final selectedModel = _ref.read(selectedModelProvider);
      final filters = selectedModel?.filters ?? const [];
      final selected = availableQuickPills(
        appSettings.quickPills,
        quickPillCandidates(tools: tools, filters: filters),
      ).toSet();

      await _surface.applyDetailPatch(
        detailId: 'quick-pills',
        clearSubtitle: true,
        items: [
          NativeSheetItemConfig(
            id: 'quick-pill:web',
            title: l10n.web,
            sfSymbol: 'magnifyingglass',
            kind: NativeSheetItemKind.toggle,
            value: selected.contains('web'),
          ),
          NativeSheetItemConfig(
            id: 'quick-pill:image',
            title: l10n.imageGen,
            sfSymbol: 'photo',
            kind: NativeSheetItemKind.toggle,
            value: selected.contains('image'),
          ),
          for (final tool in tools)
            NativeSheetItemConfig(
              id: 'quick-pill:${tool.id}',
              title: tool.name,
              sfSymbol: 'puzzlepiece.extension',
              kind: NativeSheetItemKind.toggle,
              value: selected.contains(tool.id),
            ),
          for (final filter in filters)
            NativeSheetItemConfig(
              id: 'quick-pill:filter:${filter.id}',
              title: filter.name,
              sfSymbol: 'sparkles',
              kind: NativeSheetItemKind.toggle,
              value: selected.contains('filter:${filter.id}'),
            ),
          if (selected.isNotEmpty)
            NativeSheetItemConfig(
              id: 'quick-pills-clear',
              title: l10n.clear,
              subtitle: quickActionsTitle,
              sfSymbol: 'xmark.circle',
              destructive: true,
            ),
        ],
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-quick-pills-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        'quick-pills',
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeModelPromptDetail(
    BuildContext context,
    String detailId,
    AppLocalizations l10n,
  ) async {
    final encodedModel = detailId.substring('model-prompt:'.length);
    final modelId = Uri.decodeComponent(encodedModel);

    Future<void> patchFailure() async {
      await _surface.applyDetailPatch(
        detailId: detailId,
        clearSubtitle: true,
        items: [
          NativeSheetItemConfig(
            id: 'model-prompt-error:$encodedModel',
            title: l10n.unableToLoadModels,
            sfSymbol: 'exclamationmark.triangle',
            kind: NativeSheetItemKind.info,
          ),
        ],
      );
    }

    final api = _ref.read(apiServiceProvider);
    if (api == null) {
      await patchFailure();
      return;
    }

    final userId = _ref.read(currentUserProvider2)?.id;
    final detail = await api.getModelDetails(modelId);
    // Read for an account since gone: its prompt is not put on the page
    // another account opens by the same id, which a save would send.
    if (!context.mounted ||
        !identical(_ref.read(apiServiceProvider), api) ||
        _ref.read(currentUserProvider2)?.id != userId) {
      return;
    }
    if (detail == null) {
      await _surface.applyDetailPatch(
        detailId: detailId,
        clearSubtitle: true,
        items: [
          NativeSheetItemConfig(
            id: 'model-prompt-error:$encodedModel',
            title: l10n.modelNoEditableServerRecord,
            sfSymbol: 'exclamationmark.triangle',
            kind: NativeSheetItemKind.info,
          ),
        ],
      );
      return;
    }

    final writeAccess = modelRecordWritable(detail);
    final prompt = modelSystemPromptOf(detail) ?? '';

    final items = writeAccess
        ? [
            NativeSheetItemConfig(
              id: 'model-system-prompt:$encodedModel',
              title: l10n.enterSystemPrompt,
              sfSymbol: 'text.bubble',
              kind: NativeSheetItemKind.multilineTextField,
              value: prompt,
              placeholder: l10n.enterSystemPrompt,
            ),
          ]
        : [
            NativeSheetItemConfig(
              id: 'model-prompt-readonly:$encodedModel',
              title: l10n.modelNoWriteAccessDescription,
              subtitle: prompt.isEmpty ? '—' : prompt,
              sfSymbol: 'lock',
              kind: NativeSheetItemKind.info,
            ),
          ];

    await _surface.applyDetailPatch(
      detailId: detailId,
      subtitle: l10n.modelSystemPromptEditorDescription,
      items: items,
    );
  }

  /// What's New: the releases bundled with the app, up to this one.
  Future<void> _hydrateNativeReleaseNotesDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final locale = Localizations.localeOf(context);
      final packageInfo = await _ref.read(packageInfoProvider.future);
      final notes = latestBundledReleaseNotesForVersion(
        currentVersion: packageInfo.version,
        notes: await const ReleaseNotesRepository().load(locale),
      );
      await _applyNativeDetail(
        buildNativeReleaseNotesDetail(
          l10n,
          notes: notes,
          reviewUrl: reviewUrlForPlatform(),
          supportUrl: buyMeACoffeeUrl,
        ),
      );
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-release-notes-hydration-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      await _patchNativeDetailError(
        NativeSheetRoutes.releaseNotesManual,
        l10n.errorMessage,
      );
    }
  }

  /// The licenses of the packages the app ships, by package, read once.
  Future<Map<String, List<String>>>? _licenses;

  Future<Map<String, List<String>>> _readLicenses() async {
    final byPackage = <String, List<String>>{};
    await for (final entry in LicenseRegistry.licenses) {
      final text = entry.paragraphs
          .map(
            (paragraph) =>
                paragraph.indent > 0 &&
                    paragraph.indent != LicenseParagraph.centeredIndent
                ? '${'  ' * paragraph.indent}${paragraph.text}'
                : paragraph.text,
          )
          .join('\n\n');
      for (final package in entry.packages) {
        byPackage.putIfAbsent(package, () => []).add(text);
      }
    }
    return byPackage;
  }

  /// The licenses, read once; null when they could not be read, which a
  /// later visit tries again.
  Future<Map<String, List<String>>?> _readLicensesOnce() async {
    try {
      return await (_licenses ??= _readLicenses());
    } catch (error, stackTrace) {
      _licenses = null;
      DebugLogger.error(
        'licenses-read-failed',
        scope: 'native-sheet',
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> _hydrateNativeLicensesDetail(AppLocalizations l10n) async {
    final licenses = await _readLicensesOnce();
    if (licenses == null) {
      await _patchNativeDetailError(
        NativeSheetRoutes.openSourceLicenses,
        l10n.errorMessage,
      );
      return;
    }
    await _applyNativeDetail(
      buildNativeLicensesDetail(l10n, {
        for (final MapEntry(:key, :value) in licenses.entries)
          key: value.length,
      }),
      detailSheets: [
        for (final package in licenses.keys)
          buildNativeLoadingDetail(
            l10n: l10n,
            id: '$nativeLicensePagePrefix${Uri.encodeComponent(package)}',
            title: package,
          ),
      ],
    );
  }

  Future<void> _hydrateNativeLicenseDetail(
    AppLocalizations l10n,
    String detailId,
  ) async {
    final package = Uri.decodeComponent(
      detailId.substring(nativeLicensePagePrefix.length),
    );
    final licenses = await _readLicensesOnce();
    if (licenses == null) {
      await _patchNativeDetailError(detailId, l10n.errorMessage);
      return;
    }
    await _applyNativeDetail(
      buildNativeLicenseDetail(package, licenses[package] ?? const []),
    );
  }

  /// Shows the connection's health now, then again each time it changes,
  /// until the page leaves the screen.
  void _followSocketHealth(AppLocalizations l10n) {
    final socket = _ref.read(socketServiceProvider);
    _socketHealthUpdates?.cancel();
    _socketHealthUpdates = null;
    Future<void> show(SocketHealth? health) => _surface.applyDetailPatch(
      detailId: nativeSocketHealthDetailId,
      subtitle: nativeSocketHealthSummary(l10n, health),
      items: nativeSocketHealthItems(l10n, health),
    );
    unawaited(show(socket?.currentHealth));
    if (socket == null) return;
    _socketHealthUpdates = socket.healthStream.listen(
      (health) => unawaited(show(health)),
    );
  }

  /// Stops keeping page [detailId] current; it has left the screen.
  void stopFollowing(String detailId) {
    if (detailId != nativeSocketHealthDetailId) return;
    _socketHealthUpdates?.cancel();
    _socketHealthUpdates = null;
  }

  Future<void> _patchNativeDetailError(
    String detailId,
    String title, {
    List<NativeSheetItemConfig> actions = const [],
  }) {
    return _surface.applyDetailPatch(
      detailId: detailId,
      clearSubtitle: true,
      items: [
        NativeSheetItemConfig(
          id: '$detailId-error',
          title: title,
          sfSymbol: 'exclamationmark.triangle',
          kind: NativeSheetItemKind.info,
        ),
        ...actions,
      ],
    );
  }

  Future<void> _applyNativeDetail(
    NativeSheetDetailConfig detail, {
    List<NativeSheetDetailConfig> detailSheets = const [],
  }) => _surface.applyDetail(detail, detailSheets: detailSheets);
}

/// The colour a palette row previews in Appearance, as ARGB: the palette's
/// primary, its ink and buttons, drawn as one disc beside the palette's
/// name (as Calendar marks a calendar), so Conduit reads as the monochrome
/// it is and a coloured palette shows its hue.
List<int> nativePaletteSwatches(TweakcnThemeVariant variant) => [
  variant.primary.toARGB32(),
];

/// The colours a Color Scheme tile paints its miniature screen with, as
/// ARGB: the palette's background, ink, fill and border in one appearance.
List<int> nativeSchemePreviewSwatches(TweakcnThemeVariant variant) => [
  variant.background.toARGB32(),
  variant.foreground.toARGB32(),
  variant.card.toARGB32(),
  variant.border.toARGB32(),
];
