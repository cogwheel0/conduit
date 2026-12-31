import 'dart:async';

import 'package:flutter/foundation.dart'
    show LicenseParagraph, LicenseRegistry, TargetPlatform, defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart';
import 'package:flutter/services.dart';
import 'package:uuid/uuid.dart';

import '../../features/chat/providers/text_to_speech_provider.dart';
import 'native_voice_samples.dart';

import 'package:conduit_core/features/chat/composer/dictation_auto_send.dart';
import 'package:conduit_core/features/chat/read_aloud/read_finished_answers.dart';
import 'package:conduit_core/features/chat/models/model_selector_layout.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show modelControlChoicesProvider, modelControlStates;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';

import '../../l10n/app_localizations.dart';
import '../../shared/theme/theme_extensions.dart';
import '../../shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/settings_pages/device_palette_provider.dart';

import 'package:conduit_core/models/account_metadata.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/model_controls.dart';
import 'package:conduit_core/features/terminal/models/terminal_agent_model.dart'
    show isTerminalAgentModel;
import 'package:conduit_core/utils/model_display_name.dart';
import 'package:conduit_core/models/server_about_info.dart';
import 'package:conduit_core/models/server_memory.dart';

import '../network/image_header_utils.dart';

import 'package:conduit_core/persistence/account_scoped_preferences.dart';
import 'package:conduit_core/providers/kept_only_here.dart';
import 'package:conduit_core/navigation/route_redirect.dart'
    show isSettingsPageClosedInDemo;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show libreChatRegistryProvider, libreChatSessionProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show primaryAccountProvider;
import 'package:conduit_core/utils/user_display_name.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import '../../features/hermes/widgets/hermes_connection_switcher.dart'
    show hermesConnectionPressedProvider;
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/calendar/providers/calendar_providers.dart'
    show calendarAvailableProvider;
import 'package:conduit_core/features/notifications/providers/notification_permission.dart';
import 'package:conduit_core/features/notifications/providers/notification_target_providers.dart'
    show notificationTargetsAvailableProvider;

import 'package:conduit_core/models/socket_health.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart';
import '../../features/push/widgets/push_target_actions.dart'
    show pushTargetTitle;
import '../../features/notifications/services/local_notification_service.dart'
    show localNotificationServiceProvider;

import '../utils/model_icon_utils.dart';
import '../utils/model_logos.dart';

import 'package:conduit_core/utils/model_sort_utils.dart';
import 'package:conduit_core/utils/read_settled.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show
        appleOnDeviceEnabledProvider,
        applePccEnabledProvider,
        applePccPlatformSupportedProvider,
        directConnectionProfilesProvider;

import '../utils/native_librechat_server_pages.dart';
import '../utils/current_localizations.dart';
import '../utils/native_sheet_utils.dart';
import 'native_sheet_avatar_bytes_hydrator.dart';
import 'native_profile_root.dart';
import 'native_sheet_bridge.dart';
import 'native_settings_readers.dart';
import 'native_sheet_effort_row.dart';
import '../../features/release_notes/data/release_links.dart';
import '../../features/release_notes/data/release_notes_repository.dart';
import '../../features/release_notes/release_notes_presenter.dart'
    show latestBundledReleaseNotesForVersion;
import 'package:conduit_core/features/support/support_links.dart';
import '../../features/settings/pages/webhook_settings_pages.dart'
    show readNotificationTargets, webhookListPageId;
import '../../features/settings/pages/direct_connection_settings_page_builders.dart'
    show directAccountsChildPages;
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
import 'package:conduit_core/utils/read_settled.dart' show forgetFailure;

import '../../shared/theme/theme_providers.dart';
import '../../shared/services/app_package_info.dart';
import '../../shared/utils/model_picker_subtitles.dart';

export 'native_settings_readers.dart';

part 'native_notification_sections.dart';
part 'native_voice_pages.dart';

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

@visibleForTesting
ReasoningEffortPolicy nativeModelSelectorReasoningEffortPolicy(
  bool hydrated,
  ReasoningEffortPolicy hydratedPolicy,
) => hydrated ? hydratedPolicy : ReasoningEffortPolicy.unsupported;

class NativeSheetHydrationService {
  NativeSheetHydrationService(this._ref) {
    final sheetEvents = NativeSheetBridge.instance.events.listen((event) {
      if (event is NativeSheetDismissed) {
        _appearanceDetailPresented = false;
        _openPage = null;
        _forgetFailedReads();
        _profileRoot = null;
        _newLanguagePages = const {};
        // A Notifications load still on its way has no page left to fill,
        // and the pages it would hand over were forgotten with the sheet.
        _notificationsHydration.begin();
        stopFollowing(nativeSocketHealthDetailId);
        stopFollowing(nativeAccountsDetailId);
        _stopFollowingAutoSend();
      } else if (event is NativeSheetDetailLeft) {
        stopFollowing(event.detailId);
      }
      _voiceSamples.handle(event);
    });
    _ref.onDispose(_voiceSamples.close);
    _ref.onDispose(_forgetFailedReads);
    _ref.onDispose(sheetEvents.cancel);
    _ref.onDispose(() => _hermesMark?.close());
    _ref.onDispose(() => _socketHealthUpdates?.cancel());
    _ref.onDispose(_stopFollowingAutoSend);
    _ref.onDispose(() => stopFollowing(nativeAccountsDetailId));
    // The native sheet keeps the rows it was handed, so a language chosen
    // inside it left every label in the old language until the sheet was
    // reopened. Hand it rows built in the new language: the root, where the
    // language is picked, and Appearance when it was opened.
    _ref.listen<Locale?>(appLocaleProvider, (previous, next) {
      if (previous == next) return;
      if (!_appearanceDetailPresented && _profileRoot == null) return;
      unawaited(_rehydrateAfterLocaleChange());
    });
    // It can have changed in the system's settings while its page was open.
    _ref.listen(notificationPermissionProvider, (_, _) {
      if (_openPage != NativeSheetRoutes.notificationSettings) return;
      unawaited(hydrateDetail(NativeSheetRoutes.notificationSettings));
    });
  }

  final Ref _ref;
  late final _voiceSamples = NativeVoiceSamples(_ref.container);
  SettingsSurface get _surface => _ref.read(settingsSurfaceProvider);
  bool _appearanceDetailPresented = false;

  /// The connection's health, followed while its page is on screen.
  StreamSubscription<SocketHealth>? _socketHealthUpdates;

  /// The Auto-Send switch that counts, and the one for reading finished
  /// answers, followed while Voice is on screen.
  ProviderSubscription<AccountOrDeviceSwitch>? _autoSend, _readFinished;

  /// Whether Preview Voice can be used, followed for as long.
  ProviderSubscription<bool>? _previewAllowed;
  var _voiceOnScreen = false;

  /// The saved accounts and the one in charge, followed while Accounts is on
  /// screen. Each time it opens has a list of its own.
  List<ProviderSubscription<Object?>> _accountsShown = const [];
  MemoryOwner? _memoryOwner;
  NativeProfileRoot? _profileRoot;
  ProviderSubscription<String?>? _hermesMark;

  /// The page open in the native sheet. An iPad shows it beside the first one.
  String? _openPage;

  /// The failed reads that page waits for ([_readFor]).
  final _failedReads =
      <ProviderBase<AsyncValue<Object?>>, ProviderSubscription<Object?>>{};

  /// The pages as a language chosen in the sheet has them, each until it was
  /// open since.
  Map<String, NativeSheetDetailConfig> _newLanguagePages = const {};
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
  /// account it was built for, so [refreshProfileRoot] can rebuild it, and
  /// the [pages] it leads to.
  void rememberProfileRoot(
    NativeProfileRootAccount? account, {
    NativeProfileSheetPages? pages,
    Future<void> Function({bool read})? showProfile,
  }) {
    _hermesMark ??= followHermesMark(_ref.container, refreshProfileRoot);
    _profileRoot = NativeProfileRoot(
      account: account,
      pages: pages,
      showProfile: showProfile,
      api: _ref.read(apiServiceProvider),
      userId: _ref.read(currentUserProvider2)?.id,
    );
  }

  /// Saves what an editor of the open sheet changed. The sheet has it at once,
  /// for an editor opened again before the server answers, and then what the
  /// server has. All of that is for the sheet and the sign-in it was asked in.
  /// Returns whether there is nothing to say: false once it was refused.
  Future<bool> saveProfileEdit(AccountProfileChange change) async {
    final root = _profileRoot;
    final profiles = _ref.read(accountProfileProvider.notifier);
    final session = profiles.session;
    bool mine() =>
        identical(_profileRoot, root) && profiles.session == session;
    void show({required bool read}) {
      if (mine()) unawaited(root?.showProfile?.call(read: read));
    }

    final edit = profiles.edit(change);
    show(read: false);
    final AccountMetadata saved;
    try {
      saved = await edit;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-edit-profile-commit-failed',
        scope: 'settings/profile',
        error: error,
        stackTrace: stackTrace,
      );
      // The next edit reads the server itself.
      show(read: !profiles.saving);
      return profiles.session != session;
    }
    show(read: false);
    final account = root?.account;
    final name = saved.name.trim();
    if (mine() &&
        account != null &&
        name.isNotEmpty &&
        name != account.displayName) {
      root!.account = NativeProfileRootAccount(
        displayName: name,
        email: account.email,
      );
      await refreshProfileRoot();
    }
    return true;
  }

  /// The root last remembered was not shown.
  void forgetProfileRoot() => _profileRoot = null;

  /// Rebuilds the rows of the open native Settings root, for when something
  /// it shows (Advanced, the language) changed while it was up. Nothing is
  /// sent once another account has taken over: the sheet on screen belongs to
  /// the one it was built for. Returns whether the sheet took the new rows.
  /// In a [newLanguage] the pages it leads to are handed over again, too.
  Future<bool> refreshProfileRoot({bool newLanguage = false}) async {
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
    // Whether the refresh is over: the sheet would not take a step of it, so
    // it is gone, or it closed meanwhile, whatever stands there now.
    bool over({required bool taken}) {
      final own = identical(_profileRoot, root);
      if (own && !taken) _profileRoot = null;
      return !own || !taken;
    }

    final pages = newLanguage ? root.pages?.call(l10n) : null;
    if (pages?.profile case final profile?
        when over(
          taken: await NativeSheetBridge.instance.updateProfile(profile),
        )) {
      return false;
    }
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
        onlyHere: _ref.read(keptOnlyHereProvider),
        messagesWait: readNativeMessagesWait(_ref.read),
      ),
      detailSheets: pages?.details ?? const [],
    );
    if (over(taken: applied)) return false;
    if (pages != null) {
      if (over(
        taken: await NativeSheetBridge.instance.updateProfileEditors(
          pages.editors,
        ),
      )) {
        return false;
      }
      _newLanguagePages = {for (final page in pages.details) page.id: page};
      if (_openPage case final open?) await _showInNewLanguage(open);
    }
    return true;
  }

  /// The models for a picker that opens. It shows these for as long as it is
  /// open: what a fresh read brings is there the next time, so no row moves
  /// under a finger.
  Future<List<Model>> loadModels({bool refreshOnError = true}) async {
    final modelsAsync = _ref.read(modelsProvider);
    if (modelsAsync.hasValue) {
      unawaited(_ref.read(modelsProvider.notifier).readAgain());
      return modelsAsync.requireValue;
    }
    if (modelsAsync.hasError && !modelsAsync.isLoading && refreshOnError) {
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
      // The sheet shows what is known as it opens: pinning is back the next time.
      if (allowsPinning) {
        forgetFailure(container, personalizationSettingsProvider);
      }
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

      final listedOptions = [
        ...leadingOptions,
        ...orderedModels.map((model) {
          if (isHermesModel(model)) {
            return NativeSheetModelOption(
              id: model.id,
              name: model.name,
              subtitle: modelDescriptionText(l10n, model),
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
      final modelOptions = avatarHydrator.withFetchedAvatars(
        api: api,
        options: listedOptions,
      );
      final nativePresentationOptions = avatarHydrator
          .prepareForNativePresentation(api: api, options: modelOptions);
      final activeHydrationGeneration = _modelSelectorHydration.begin();
      hydrationGeneration = activeHydrationGeneration;
      final presentationId = const Uuid().v4();
      final effortRow = effortModel == null
          ? null
          : NativeSheetEffortRow(
              _ref,
              effortModel,
              presentationId,
              bridge.updateModelSelectorReasoningEffort,
            );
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
            : reasoningEffortInOpenChat(
                _ref.read,
                effortModel,
                pick: reasoningEffortForModel(_ref.read, effortModel),
              ),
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
            ? (modelId) async {
                try {
                  await _ref
                      .read(personalizationSettingsProvider.notifier)
                      .togglePinnedModel(modelId);
                } catch (_) {
                  // Over the picker, which has the row right as it opens again.
                  final l10n = currentAppLocalizations();
                  await bridge.presentAlert(
                    title: l10n.errorMessage,
                    actions: [NativeSheetAlertAction('ok', l10n.ok)],
                  );
                }
              }
            : null,
        onReasoningEffortChanged: effortPolicy.visible ? effortRow?.pick : null,
        models: nativePresentationOptions,
        rethrowErrors: rethrowErrors,
      );
      if (effortRow != null && effortHydration != null) {
        unawaited(
          effortHydration
              .then((detail) async {
                if (!detail.canUsePersonalizationFallback ||
                    !context.mounted ||
                    !_modelSelectorHydration.isActive(
                      activeHydrationGeneration,
                    ) ||
                    !identical(_ref.read(apiServiceProvider), api)) {
                  return;
                }
                await effortRow.show();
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
      await refreshProfileRoot(newLanguage: true);
    } catch (error, stackTrace) {
      DebugLogger.error(
        'native-sheet-locale-rehydrate-failed',
        scope: 'native-sheet/hydration',
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Fills in page [detailId] as it comes on screen. Only this starts to
  /// follow what a page shows: [hydrateDetail] alone can finish a change after
  /// the page has closed.
  Future<void> openDetail(String detailId) {
    _openPage = detailId;
    _forgetFailedReads();
    if (detailId == NativeSheetRoutes.voice) {
      _voiceOnScreen = true;
    } else {
      _stopFollowingAutoSend();
    }
    if (detailId == nativeAccountsDetailId) {
      _followAccounts();
    } else {
      stopFollowing(nativeAccountsDetailId);
    }
    if (detailId == NativeSheetRoutes.notificationSettings) {
      unawaited(
        _ref.read(notificationPermissionProvider.notifier).pageOpened(),
      );
    }
    return _newLanguagePages.containsKey(detailId)
        ? _showInNewLanguage(detailId)
        : hydrateDetail(detailId);
  }

  /// Draws page [detailId] again after the language changed: as it was handed
  /// over, unless that only says that it loads, and then as it fills in. What
  /// is typed on it stays.
  Future<void> _showInNewLanguage(String detailId) async {
    final page = _newLanguagePages[detailId];
    _newLanguagePages = {..._newLanguagePages}..remove(detailId);
    if (page != null && !isNativeLoadingDetail(page)) {
      await _surface.applyDetailPatch(
        detailId: detailId,
        title: page.title,
        items: page.items,
        sections: page.sections,
      );
    }
    await hydrateDetail(detailId);
  }

  Future<void> hydrateDetail(String detailId) async {
    final ctx = NavigationService.context;
    if (ctx == null || !ctx.mounted) return;
    final l10n = AppLocalizations.of(ctx);
    if (l10n == null) return;

    if (demoIsOn(_ref.read) && isSettingsPageClosedInDemo(detailId)) return;

    // Another page on screen means the health page is not.
    if (detailId != nativeSocketHealthDetailId) _stopFollowingHealth();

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
      case nativeAccountsAddItemId:
        // Accounts hands it over filled in, but it can be open when every
        // page is forgotten, or be opened before Accounts is read again.
        final known = _ref.read(settingsPagesProvider);
        await _applyNativeDetail(
          readNativeAddAccountDetail(_ref.read, l10n),
          detailSheets: [
            for (final page in [
              ...buildHermesAccountsDetails(l10n),
              ..._directAccountsPages(l10n),
            ])
              if (!known.contains(page.id)) page,
          ],
        );
        return;
      case nativeAccountsDetailId:
        // As they are now: the Direct providers may have been read since the
        // sheet opened, and a pushed page comes back to this one.
        final shown = _accountsShown;
        await settleNativeAccountsDetail(_ref.read);
        // Left meanwhile: the server's page opened from it would be put back
        // to loading.
        if (!identical(shown, _accountsShown)) return;
        final accounts = readNativeAccountsDetail(_ref.read, l10n);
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
            ...readLibreChatServerLoadingPages(_ref.read, l10n),
            // Direct's pages and its accounts', and the editor adding one.
            ..._directAccountsPages(l10n),
          ],
        );
        return;
      case 'password':
        await _hydrateNativePasswordDetail(ctx, l10n);
        return;
      case NativeSheetRoutes.appearance:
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
      case 'memory-manage':
        await _hydrateNativeMemoryManageDetail(ctx, l10n);
        return;
      case 'system-prompt':
        await _hydrateNativeSystemPromptDetail(ctx, l10n);
        return;
      case 'personalization-memory':
        await _hydrateNativeMemoryDetail(ctx, l10n);
        return;
    }
  }

  /// Direct's pages that Accounts and Add Account open.
  List<NativeSheetDetailConfig> _directAccountsPages(AppLocalizations l10n) {
    final apple = _ref.read(applePccPlatformSupportedProvider);
    return directAccountsChildPages(
      l10n,
      profiles: _ref.read(directConnectionProfilesProvider).value ?? const [],
      appleOnDevice: apple && _ref.read(appleOnDeviceEnabledProvider),
      applePcc: apple && _ref.read(applePccEnabledProvider),
    );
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
  /// start from the profile held, so the page waits on its loading row until
  /// that has been read from the server again; when that fails, the copy
  /// the app holds is shown, and with none the page says so.
  ///
  /// Never the native sheet's: its editors hold a profile of their own, which
  /// this doesn't hand over. The sheet fills in its page itself
  /// ([rememberProfileRoot]).
  Future<void> hydrateFlutterProfileDetail(AppLocalizations l10n) async {
    const pageId = NativeSheetRoutes.profile;
    final user = _ref.read(currentUserProvider2);
    if (user == null) {
      await _patchNativeDetailError(
        pageId,
        l10n.unableToLoadProfile,
        retry: l10n.retry,
      );
      return;
    }
    final api = _ref.read(apiServiceProvider);
    // The copy kept from before an earlier refresh that failed counts too,
    // but never one left from another account.
    AccountMetadata? held() {
      final profiles = _ref.read(accountProfileProvider.notifier);
      final held = api == null
          ? _ref.read(accountProfileProvider).value
          : profiles.profileOn(api.serverConfig.id);
      return held?.id == user.id ? profiles.withEdits(held!) : null;
    }

    final cached = held();
    final visit = ++_profileVisits;
    try {
      await _ref
          .read(accountProfileProvider.notifier)
          .refresh()
          .timeout(const Duration(seconds: 5));
    } catch (error) {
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
    // Read or not, what is held now can be newer than the copy from before: an
    // edit may have been saved meanwhile.
    final profile = held() ?? cached;
    if (profile == null) {
      await _patchNativeDetailError(
        pageId,
        l10n.unableToLoadProfile,
        retry: l10n.retry,
      );
      return;
    }
    _ref
        .read(settingsPagesProvider.notifier)
        .patch(
          detailId: pageId,
          title: nativeProfileTitle(l10n),
          items: const [],
          clearSubtitle: true,
          sections: buildNativeProfileDetailSections(
            l10n,
            // The name the profile was just read with, which the Name editor
            // starts from too.
            displayName: profile.name.trim().isNotEmpty
                ? profile.name.trim()
                : deriveUserDisplayName(user, fallback: l10n.userFallbackName),
            accountProfile: profile,
          ),
        );
  }

  Future<void> _hydrateNativePersonalizationDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final (settings, models) = await _both(
        _readFor(NativeSheetRoutes.personalization, personalizationSettingsProvider),
        _readFor(NativeSheetRoutes.personalization, modelsProvider),
      );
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
        retry: l10n.retry,
      );
    }
  }

  Future<void> _hydrateNativeAiMemoryDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final settingsFuture = _readFor(NativeSheetRoutes.aiMemory, personalizationSettingsProvider);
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
        retry: l10n.retry,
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

  /// The notification switches the account keeps, as this phone has them now.
  Object _accountNotificationPrefs() {
    final s = _ref.read(appSettingsProvider);
    return (
      s.notificationsEnabled,
      s.notificationSound,
      s.notificationSoundAlways,
    );
  }

  /// Reads the account's own switches and shows the page again where they
  /// differ from [shown], what this phone had kept as the page was built. While
  /// they can't be read, the page stays as it is ([_readFor] goes on trying).
  Future<void> _followAccountNotificationPrefs(
    int generation,
    Object shown,
  ) async {
    if (!_ref.read(openWebUiAccountAvailableProvider)) return;
    try {
      await _readFor(
        NativeSheetRoutes.notificationSettings,
        personalizationSettingsProvider,
      );
    } catch (_) {
      return;
    }
    if (_notificationsHydration.isActive(generation) &&
        _accountNotificationPrefs() != shown) {
      await hydrateDetail(NativeSheetRoutes.notificationSettings);
    }
  }

  /// Shows the local toggles at once, then adds the Webhook destinations group
  /// once the bounded permission and list reads settle.
  Future<void> _hydrateNativeNotificationsDetail(AppLocalizations l10n) async {
    final generation = _notificationsHydration.begin();
    try {
      final api = _ref.read(apiServiceProvider);
      final shown = _accountNotificationPrefs();
      await _applyNativeDetail(
        NativeSheetDetailConfig(
          id: NativeSheetRoutes.notificationSettings,
          title: l10n.notificationsTitle,
          sections: _nativeNotificationToggleSections(l10n),
        ),
        detailSheets: _nativePushDetailSheets(l10n),
      );
      unawaited(_followAccountNotificationPrefs(generation, shown));
      final distributorsRead = await _readPushDistributors();
      final exactRead = await _readExactReminders();
      if ((await localAlertsLoaded(_ref) || distributorsRead || exactRead) &&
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
                    for (final theme in [
                      ...TweakcnThemes.all,
                      if (_ref.read(devicePaletteProvider) case final device?)
                        TweakcnThemeDefinition.fromCore(device),
                    ])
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
    // Appearance reads only local settings, so it is applied first, and a
    // failure reading the connection cannot replace it with an error row.
    await _applyNativeAppearanceDetail(l10n);
    try {
      if (!context.mounted) return;
      final appSettings = _ref.read(appSettingsProvider);
      final transportAvail = _ref.read(socketTransportOptionsProvider);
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
      await _patchNativeDetailError(
        NativeSheetRoutes.dataConnection,
        l10n.unableToLoadOpenWebuiSettings,
      );
    }
  }

  Future<void> _hydrateNativeSystemPromptDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final settings = await _readFor('system-prompt', personalizationSettingsProvider);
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
        retry: l10n.retry,
      );
    }
  }

  Future<void> _hydrateNativeMemoryDetail(
    BuildContext context,
    AppLocalizations l10n,
  ) async {
    try {
      final (settings, memories) = await _both(
        _readFor('personalization-memory', personalizationSettingsProvider),
        _readFor('personalization-memory', userMemoriesProvider)
            .then<List<ServerMemory>?>((memories) => memories)
            .onError<ServerMemoriesOffException>((_, _) => null),
      );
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
        retry: l10n.retry,
      );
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
      final memories = await _readFor('memory-manage', userMemoriesProvider);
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
        buildNativeMemoryList(l10n, memories),
        detailSheets: buildNativeMemoryPages(
          l10n,
          memories,
          _ref.read(unsavedMemoriesProvider),
          advanced: advanced,
        ),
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
        retry: l10n.retry,
      );
    }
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

  /// Draws Accounts again when its accounts are read anew: after a switch the
  /// page can describe itself before they are, with the last one still ticked.
  void _followAccounts() {
    if (_accountsShown.isNotEmpty) return;
    void redraw() => unawaited(hydrateDetail(nativeAccountsDetailId));
    // Not this service's own listeners, which pause while nobody watches it.
    ProviderSubscription<Object?> read<T>(
      ProviderListenable<AsyncValue<T>> provider,
    ) => _ref.container.listen<AsyncValue<T>>(provider, (_, next) {
      if (!next.isLoading) redraw();
    });
    _accountsShown = [
      read(openWebUiAccountsProvider),
      read(libreChatRegistryProvider),
      read(libreChatSessionProvider),
      for (final inUse in <ProviderListenable<Object?>>[
        primaryAccountProvider,
        hermesConnectionPressedProvider,
        hermesActiveConnectionIdProvider,
        hermesEnabledProvider,
      ])
        _ref.container.listen(inUse, (_, _) => redraw()),
    ];
  }

  /// Stops keeping page [detailId] current; it has left the screen.
  void stopFollowing(String detailId) {
    if (_openPage == detailId) {
      _openPage = null;
      _forgetFailedReads();
    }
    if (detailId == NativeSheetRoutes.voice) _stopFollowingAutoSend();
    if (detailId == nativeAccountsDetailId) {
      for (final shown in _accountsShown) {
        shown.close();
      }
      _accountsShown = const [];
    }
    if (detailId == nativeSocketHealthDetailId) _stopFollowingHealth();
  }

  void _stopFollowingHealth() {
    _socketHealthUpdates?.cancel();
    _socketHealthUpdates = null;
  }

  Future<void> _patchNativeDetailError(
    String detailId,
    String title, {
    /// What the row that loads the page again reads, where that can help.
    String? retry,
  }) {
    return _surface.applyDetailPatch(
      detailId: detailId,
      clearSubtitle: true,
      items: buildNativeDetailErrorItems(detailId, title, retry: retry),
    );
  }

  /// Loads the page [detailId] again, asked for on the page that said it
  /// couldn't be loaded.
  Future<void> retryDetail(String detailId, AppLocalizations l10n) {
    if (detailId == NativeSheetRoutes.profile) {
      // The sheet's own way, which hands it the profile first.
      return _profileRoot?.showProfile?.call() ??
          hydrateFlutterProfileDetail(l10n);
    }
    // Asked for now, not when they are due to be tried again.
    final failed = _failedReads.keys.toList();
    _forgetFailedReads();
    for (final read in failed) {
      forgetFailure(_ref.container, read);
    }
    return hydrateDetail(detailId);
  }

  /// [provider]'s value for page [detailId], read again when the last read
  /// failed, or its error as soon as that is known. The page then says so, and
  /// loads by itself once the value is there: it is waited for until the page
  /// is left, and Riverpod goes on trying only while somebody does. The memories
  /// have no such tries ([userMemoriesProvider]). They are read again once a
  /// server that was away answers (`UnansweredReads`), and after an error of the
  /// server's own by Retry or when the page is opened.
  Future<T> _readFor<T>(
    String detailId,
    ProviderBase<AsyncValue<T>> provider,
  ) async {
    final state = _ref.read(provider);
    try {
      if (state.retrying) {
        Error.throwWithStackTrace(state.error!, state.stackTrace!);
      }
      if (state.hasError && !state.isLoading) _ref.invalidate(provider);
      final value = await readFirstAnswer(_ref.container, provider);
      _failedReads.remove(provider)?.close();
      return value;
    } catch (_) {
      if (_openPage == detailId) {
        void take(AsyncValue<T> next) {
          if (next is AsyncData && !next.isLoading) {
            _failedReads.remove(provider)?.close();
            unawaited(hydrateDetail(detailId));
          }
        }

        _failedReads[provider]?.close();
        final waiting = _failedReads[provider] = _ref.container.listen<AsyncValue<T>>(
          provider,
          (_, next) => take(next),
        );
        // It can have come since the failure.
        take(waiting.read());
      }
      rethrow;
    }
  }

  /// Both, or the first failure without waiting for the other.
  Future<(A, B)> _both<A, B>(Future<A> a, Future<B> b) async {
    await Future.wait<Object?>([a, b], eagerError: true);
    return (await a, await b);
  }

  void _forgetFailedReads() {
    for (final waiting in _failedReads.values) {
      waiting.close();
    }
    _failedReads.clear();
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
