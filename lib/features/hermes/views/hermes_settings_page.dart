import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../shared/services/navigation_service.dart';
import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/connection_components.dart';
import '../../../shared/widgets/themed_dialogs.dart';
import '../../../shared/widgets/utility_components.dart';
import '../controllers/hermes_connection_controller.dart';
import '../widgets/hermes_connection_switcher.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_connection_service.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';

import 'hermes_desktop_connection_section.dart';
import '../../tailscale/widgets/tailscale_peer_picker.dart';
import 'hermes_settings_sections.dart';

/// The Hermes connection form of first-run setup and of the account
/// sheet: name, server URL, credentials. Settings edits saved connections in
/// pages of its own (`HermesSettingsPages`).
class HermesSettingsPage extends ConsumerStatefulWidget {
  const HermesSettingsPage({
    super.key,
    this.isOnboarding = false,
    this.connectionId,
    this.onFinished,
  }) : assert(
         isOnboarding || onFinished != null,
         'Outside onboarding the form is part of the account sheet.',
       );

  /// When true, the page is shown as a first-run setup step for the active
  /// connection (or the first one): the enable toggle is implicit, and a
  /// "Connect" button completes onboarding into the app.
  final bool isOnboarding;

  /// Saved connection to edit; null adds a new one. Ignored in onboarding.
  final String? connectionId;

  /// Called once the connection is saved -- a new one also tested and put
  /// in use -- or deleted. Set when the form is part of the account sheet.
  final VoidCallback? onFinished;

  @override
  ConsumerState<HermesSettingsPage> createState() => _HermesSettingsPageState();
}

class _HermesSettingsPageState extends ConsumerState<HermesSettingsPage> {
  HermesConnectionController? _connectionController;

  /// The saved connection this editor opened with.
  String? _target;

  /// Stored settings and secrets of an inactive connection, the baseline its
  /// drafts are built against. The active connection reads the live state.
  HermesConfig? _stored;
  int _storedReloads = 0;
  bool _loadFailed = false;
  bool _switching = false;

  /// Work in flight that can rotate this inactive connection's stored tokens,
  /// as listing its profiles does. A switch waits for it, or it would load
  /// the tokens being replaced, and the replacements would then be refused
  /// because the connection had become active. (A test keeps the editor
  /// busy, which already holds the switch back.)
  final Set<Future<void>> _tokenWork = {};

  @override
  void initState() {
    super.initState();
    final active = ref.read(hermesConfigProvider);
    final target = _target = widget.isOnboarding
        ? active.connectionId
        : widget.connectionId;
    final config = target == active.connectionId
        ? ref.read(hermesConfigProvider.notifier).configWithSecrets
        : null;
    if (target == null) {
      _attach(widget.isOnboarding ? active : const HermesConfig());
    } else if (config != null) {
      _attach(config);
    } else {
      unawaited(_loadStored(target));
    }
  }

  void _attach(HermesConfig initial) {
    final profile = ref
        .read(hermesConnectionsProvider)
        .where((profile) => profile.id == initial.connectionId)
        .firstOrNull;
    _connectionController = HermesConnectionController(
      initialConfig: initial,
      initialNameSource: profile?.nameSource,
      gateway: ref.read(hermesConnectionGatewayProvider),
    )..addListener(_handleConnectionChanged);
  }

  Future<void> _loadStored(String connectionId) async {
    try {
      final stored = await ref
          .read(hermesConfigProvider.notifier)
          .savedConnectionConfig(connectionId);
      if (!mounted) return;
      setState(() {
        _attach(stored);
        if (!_editsActive) _stored = stored;
      });
    } catch (error) {
      DebugLogger.warning(
        'connection-load-failed',
        scope: 'hermes/connections',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (mounted) setState(() => _loadFailed = true);
    }
  }

  /// Loads a connection, or the stored baseline of the one being
  /// edited, again after reading it failed, retrying a secure-storage outage
  /// first since it blocks every read.
  Future<void> _retryLoad() async {
    final id = _connectionController?.connectionId ?? _target;
    if (id == null) return;
    setState(() => _loadFailed = false);
    if (ref.read(hermesSecretsErrorProvider) != null) {
      await ref.read(hermesConfigProvider.notifier).retrySecrets();
      if (!mounted) return;
    }
    if (_connectionController == null) {
      await _loadStored(id);
    } else {
      await _refreshStored();
    }
  }

  void _handleConnectionChanged() {
    if (mounted) setState(() {});
  }

  void _trackTokenWork(Future<void> work) {
    final settled = work.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    _tokenWork.add(settled);
    unawaited(settled.whenComplete(() => _tokenWork.remove(settled)));
  }

  HermesConnectionController get _controller => _connectionController!;

  bool get _embedded => widget.onFinished != null;

  /// Opened in the account sheet to add a connection. It stays the adding
  /// form after a Connect that saved the connection but failed to put it in
  /// use, so the next Connect finishes the job rather than only saving.
  bool get _addingInSheet => _embedded && widget.connectionId == null;

  /// Whether this editor's connection is the active one.
  bool get _editsActive {
    final id = _controller.connectionId;
    return widget.isOnboarding ||
        (id != null && id == ref.read(hermesConfigProvider).connectionId);
  }

  /// Whether the persisted baseline for this editor is loaded. An inactive
  /// connection's baseline must come from storage: comparing a draft against
  /// an empty one would read as an origin change and drop its secrets.
  bool get _baselineReady =>
      _editsActive || _controller.connectionId == null || _stored != null;

  /// The persisted state drafts compare against (origin changes, configured
  /// secrets).
  HermesConfig _saved() {
    if (_editsActive) return ref.read(hermesConfigProvider);
    if (_controller.connectionId == null) return const HermesConfig();
    return _stored ?? HermesConfig(connectionId: _controller.connectionId);
  }

  HermesConnectionMessages _messages(AppLocalizations l10n) =>
      HermesConnectionMessages(
        connecting: l10n.connecting,
        connected: l10n.connectedToServer,
        saved: l10n.saved,
        unreachable: l10n.couldNotConnectGeneric,
        tailscaleAlwaysNotConnected: l10n.tailscaleAlwaysNotConnected,
        tailscaleAlwaysNotInBuild: l10n.tailscaleAlwaysNotInBuild,
        tailscaleAlwaysNoRoute: l10n.tailscaleAlwaysNoRoute,
        tailscaleNotAllowed: l10n.tailscaleNotAllowed,
        savedServersUnread: l10n.savedServersUnread,
        persistenceFailed: l10n.directConnectionSaveFailed,
        activationFailed: l10n.hermesOnboardingFailed,
      );

  /// Asks before the draft's credentials would go unencrypted to a server
  /// the user has not agreed to send them to. True when they may go.
  Future<bool> _confirmPlainHttp() async {
    if (!_controller.needsPlainHttpConsent(_saved())) return true;
    if (!await ThemedDialogs.confirmPlainHttp(context) || !mounted) {
      return false;
    }
    _controller.grantPlainHttpConsent();
    return true;
  }

  Future<void> _finishOnboarding() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!await _confirmPlainHttp() || !mounted) return;
    final l10n = AppLocalizations.of(context)!;
    final result = await _controller.finishOnboarding(
      saved: _saved(),
      messages: _messages(l10n),
    );
    if (!mounted) return;
    if (result.outcome == HermesConnectionOutcome.success) {
      context.go(Routes.chat);
    }
  }

  void _leaveOnboarding() {
    _connectionController?.cancelPendingOnboarding();
    context.go(Routes.backendChooser);
  }

  @override
  void dispose() {
    _connectionController?.removeListener(_handleConnectionChanged);
    _connectionController?.dispose();
    super.dispose();
  }

  Future<bool> _saveSettings() async {
    if (!_baselineReady || !await _confirmPlainHttp() || !mounted) {
      return false;
    }
    final l10n = AppLocalizations.of(context)!;
    final saved = await _controller.save(_saved(), messages: _messages(l10n));
    // A save still completes after the page closes; there is nothing to reload.
    if (saved && mounted) await _refreshStored();
    return saved;
  }

  /// Reloads the stored baseline after an inactive connection was saved or
  /// its stored state changed.
  Future<void> _refreshStored() async {
    if (!mounted) return;
    final id = _controller.connectionId;
    final reload = ++_storedReloads;
    if (id == null || _editsActive) {
      if (mounted) {
        setState(() {
          _stored = null;
          _loadFailed = false;
        });
      }
      return;
    }
    try {
      final stored = await ref
          .read(hermesConfigProvider.notifier)
          .savedConnectionConfig(id);
      // Reloads can overlap and finish out of order; keep the latest read.
      if (mounted && reload == _storedReloads) {
        setState(() {
          _stored = stored;
          _loadFailed = false;
        });
      }
    } catch (error) {
      DebugLogger.warning(
        'connection-reload-failed',
        scope: 'hermes/connections',
        data: {'errorType': error.runtimeType.toString()},
      );
      // A stale baseline still guards a save; without one, Save and Test
      // stay off, so say why and offer to read it again.
      if (mounted && reload == _storedReloads && _stored == null) {
        setState(() => _loadFailed = true);
      }
    }
  }

  /// Why a connection or its stored baseline is missing, and a way to read
  /// it again.
  List<Widget> _loadFailure(AppLocalizations l10n) => [
    UtilityStatusBanner(
      message: l10n.hermesSecretsUnavailable,
      tone: UtilityStatusTone.warning,
    ),
    const SizedBox(height: Spacing.md),
    ConduitButton(
      key: const ValueKey<String>('hermes-retry-load-connection'),
      text: l10n.retry,
      isSecondary: true,
      onPressed: _retryLoad,
    ),
  ];

  /// Desktop sign-in needs the live connection: save the draft, then make
  /// this connection the active one.
  Future<bool> _prepareSignIn() async {
    if (!await _saveSettings() || !mounted) return false;
    return _editsActive || await _useConnection();
  }

  Future<bool> _useConnection() async {
    final id = _controller.connectionId;
    if (id == null || _switching) return false;
    setState(() => _switching = true);
    final switched = await ref
        .read(hermesConnectionPressedProvider.notifier)
        .during(id, (press) async {
          await Future.wait(_tokenWork.toList());
          if (!mounted) return false;
          return switchHermesConnectionFor(context, ref.read, press);
        });
    if (mounted) {
      setState(() {
        _switching = false;
        if (switched) _stored = null;
      });
    }
    return switched;
  }

  Future<void> _delete() async {
    final id = _controller.connectionId;
    if (id == null) return;
    final l10n = AppLocalizations.of(context)!;
    final name =
        ref
            .read(hermesConnectionsProvider)
            .where((profile) => profile.id == id)
            .firstOrNull
            ?.name ??
        kHermesDefaultConnectionName;
    final confirmed = await ThemedDialogs.confirm(
      context,
      title: l10n.hermesDeleteConnectionTitle,
      message: l10n.hermesDeleteConnectionMessage(name),
      confirmText: l10n.delete,
      isDestructive: true,
    );
    if (!confirmed || !mounted) return;
    // The deletion and the preference after it finish even if the page
    // closes meanwhile, when its ref is gone.
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(hermesConfigProvider.notifier).deleteConnection(id);
      // With nothing left to connect to, a Hermes-only install goes back to
      // the backend chooser instead of keeping a stale preference.
      if (container.read(hermesConnectionsProvider).isEmpty) {
        await container
            .read(primaryAccountSwitcherProvider)
            .chooseBackend(
              PreferredBackend.unset,
              from: PreferredBackend.hermes,
            );
      }
      if (mounted) widget.onFinished?.call();
    } catch (error) {
      DebugLogger.warning(
        'connection-delete-failed',
        scope: 'hermes/connections',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (!mounted) return;
      AdaptiveSnackBar.show(
        context,
        message: l10n.hermesDeleteConnectionFailed,
        type: AdaptiveSnackBarType.error,
      );
    }
  }

  /// The account sheet's Connect: tests the new connection, saves it, and
  /// puts it in use, turning Hermes on.
  Future<void> _connectInSheet() async {
    FocusManager.instance.primaryFocus?.unfocus();
    if (!await _confirmPlainHttp() || !mounted) return;
    final reachable = await _controller.testConnection(
      saved: _saved(),
      messages: _messages(AppLocalizations.of(context)!),
    );
    if (!reachable || !mounted || !await _saveSettings() || !mounted) return;
    if (!_editsActive && !await _useConnection()) return;
    if (!mounted) return;
    // Turned on, and the primary backend only where there was none: next to
    // Open WebUI or Direct it joins them.
    final container = ProviderScope.containerOf(context, listen: false);
    try {
      await container.read(hermesConfigProvider.notifier).setEnabled(true);
      await container
          .read(primaryAccountSwitcherProvider)
          .chooseBackend(PreferredBackend.hermes, from: PreferredBackend.unset);
      // It answered the test, so a sign-in it needs is there.
      await endDemoForHermes(
        container,
        joins: true,
        hasSession: (_) => true,
      );
    } catch (error) {
      DebugLogger.warning(
        'connection-enable-failed',
        scope: 'hermes/connections',
        data: {'errorType': error.runtimeType.toString()},
      );
      if (mounted) {
        AdaptiveSnackBar.show(
          context,
          message: AppLocalizations.of(context)!.hermesSwitchConnectionFailed,
          type: AdaptiveSnackBarType.error,
        );
      }
      return;
    }
    if (mounted) widget.onFinished!();
  }

  Future<void> _saveInSheet() async {
    if (await _saveSettings() && mounted) widget.onFinished!();
  }

  Future<void> _testConnection() async {
    if (!await _confirmPlainHttp() || !mounted) return;
    await _controller.testConnection(
      saved: _saved(),
      messages: _messages(AppLocalizations.of(context)!),
    );
    if (_editsActive) ref.invalidate(hermesServerStatusProvider);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final back = UtilityBackNavigation(
      label: l10n.back,
      buttonKey: const ValueKey<String>('hermes-onboarding-back-button'),
      onPressed: _leaveOnboarding,
    );
    final controller = _connectionController;
    if (controller == null) {
      final loading = [
        if (_loadFailed)
          ..._loadFailure(l10n)
        else
          const Padding(
            padding: EdgeInsets.all(Spacing.xl),
            child: Center(child: AdaptiveProgressIndicator()),
          ),
      ];
      // In the account sheet, inside its form's list: no page of its own.
      if (_embedded) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: loading,
        );
      }
      return UtilityPageScaffold.auth(
        title: l10n.backendChooserHermesTitle,
        backNavigation: back,
        body: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: loading,
        ),
      );
    }
    // An editor whose connection stops being active (switched elsewhere)
    // reloads its stored baseline before it can save again.
    ref.listen<String?>(hermesActiveConnectionIdProvider, (previous, next) {
      if (previous != next && !_editsActive && _stored == null) {
        unawaited(_refreshStored());
      }
    });
    // Probing or listing profiles can rotate an inactive connection's tokens
    // in storage; a test or save must not send or write the spent ones.
    ref.listen<int>(hermesConnectionsRevisionProvider, (_, _) {
      if (!_editsActive && _stored != null) unawaited(_refreshStored());
    });
    // Rebuild when the active connection changes or its state hydrates.
    final activeConfig = ref.watch(hermesConfigProvider);
    final editsActive = _editsActive;
    final config = editsActive ? activeConfig : _saved();
    final existing = controller.connectionId != null;
    final draftUsable =
        _baselineReady &&
        controller.draftIsUsable(config) &&
        !controller.operation.isBusy;
    final urlError = switch (controller.validationIssue) {
      HermesConnectionValidationIssue.invalidUrl =>
        l10n.directConnectionUrlInvalid,
      HermesConnectionValidationIssue.credentialsReentryRequired =>
        l10n.directConnectionCredentialsReentryRequired,
      null => null,
    };
    final gap = SizedBox(height: PlatformInfo.isIOS ? Spacing.md : Spacing.lg);
    final nameField = AccessibleFormField(
      key: const ValueKey<String>('hermes-connection-name-field'),
      enabled: !controller.operation.isBusy,
      label: l10n.name,
      hint: HermesConnectionProfile.deriveName(controller.url.text),
      controller: controller.name,
      textInputAction: TextInputAction.next,
      autocorrect: false,
      onChanged: (_) => controller.markNameChanged(),
      iosSettingsRow: PlatformInfo.isIOS,
    );
    final serverUrlField = AccessibleFormField(
      key: const ValueKey<String>('hermes-server-url-field'),
      enabled: !controller.operation.isBusy,
      label: l10n.hermesServerUrlTitle,
      hint: 'http://192.168.1.10:8642',
      controller: controller.url,
      keyboardType: TextInputType.url,
      textInputAction: TextInputAction.next,
      autocorrect: false,
      errorText: urlError,
      onChanged: (_) => controller.markUrlChanged(),
      isRequired: true,
      iosSettingsRow: PlatformInfo.isIOS,
    );
    final apiKeyField = AccessibleFormField(
      key: const ValueKey<String>('hermes-api-key-field'),
      enabled: !controller.operation.isBusy,
      label: l10n.hermesApiKeyTitle,
      hint: config.apiKey == null || config.apiKey!.isEmpty
          ? l10n.hermesApiKeyPlaceholder
          : l10n.hermesConfiguredReplacePlaceholder,
      obscureText: true,
      controller: controller.apiKey,
      keyboardType: TextInputType.visiblePassword,
      textInputAction: TextInputAction.next,
      autocorrect: false,
      onChanged: (_) => controller.markApiKeyChanged(),
      isRequired: true,
      iosSettingsRow: PlatformInfo.isIOS,
    );
    final desktopTokenField = AccessibleFormField(
      enabled: !controller.operation.isBusy,
      label: l10n.hermesLegacySessionToken,
      hint: config.desktopCredentials?.legacyToken?.isNotEmpty == true
          ? l10n.hermesConfiguredReplacePlaceholder
          : l10n.hermesLegacySessionTokenHint,
      obscureText: true,
      controller: controller.desktopLegacyToken,
      keyboardType: TextInputType.visiblePassword,
      textInputAction: TextInputAction.next,
      autocorrect: false,
      onChanged: (_) => controller.markDesktopLegacyTokenChanged(),
      isRequired:
          controller.desktopAuthKind == HermesDesktopAuthKind.legacyToken,
      iosSettingsRow: PlatformInfo.isIOS,
    );

    final content = <Widget>[
      // Its retry also clears a secure-storage outage, so it replaces that
      // banner rather than repeating it.
      if (_loadFailed && !_baselineReady) ...[
        ..._loadFailure(l10n),
        gap,
      ] else
        const HermesSecretsErrorBanner(),
      if (!widget.isOnboarding &&
          !_addingInSheet &&
          existing &&
          !editsActive) ...[
        InsetGroupedList(
          footer: l10n.hermesInactiveConnectionNotice,
          children: [
            UtilityRow(
              key: const ValueKey<String>('hermes-use-connection'),
              title: l10n.hermesUseConnection,
              titleFontWeight: PlatformInfo.isIOS ? FontWeight.w400 : null,
              foregroundColor: context.conduitTheme.accentText,
              enabled: !_switching && !controller.operation.isBusy,
              status: _switching
                  ? const AdaptiveProgressIndicator.activity(radius: 8)
                  : null,
              onTap: _switching ? null : _useConnection,
            ),
          ],
        ),
        gap,
      ],
      InsetGroupedSection(
        title: l10n.hermesConnectionModeTitle,
        flat: true,
        padding: EdgeInsets.zero,
        child: AdaptiveSegmentedControl(
          key: const ValueKey<String>('hermes-backend-mode-selector'),
          semanticLabel: l10n.hermesConnectionModeTitle,
          labels: [l10n.hermesModeResponsesApi, l10n.hermesDesktopGateway],
          selectedIndex: controller.mode == HermesBackendMode.responsesApi
              ? 0
              : 1,
          enabled: !controller.operation.isBusy,
          onValueChanged: (index) => controller.setMode(
            index == 0
                ? HermesBackendMode.responsesApi
                : HermesBackendMode.desktopGateway,
          ),
        ),
      ),
      gap,
      if (PlatformInfo.isIOS)
        InsetGroupedList(
          useNativeSurface: true,
          footer: widget.isOnboarding ? null : l10n.hermesConnectionNameHint,
          children: [
            if (!widget.isOnboarding) nameField,
            serverUrlField,
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: Spacing.md),
              child: Align(
                alignment: Alignment.centerLeft,
                child: TailscalePeerPickerButton(
                  enabled: !controller.operation.isBusy,
                  onPeerUrlSelected: (url) {
                    controller.url.text = url;
                    controller.markUrlChanged();
                  },
                ),
              ),
            ),
            if (controller.mode == HermesBackendMode.responsesApi)
              apiKeyField
            else if (controller.desktopAuthKind ==
                HermesDesktopAuthKind.legacyToken)
              desktopTokenField,
          ],
        )
      else
        InsetGroupedSection(
          title: l10n.hermesConnectionDetailsTitle,
          flat: true,
          padding: EdgeInsets.zero,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!widget.isOnboarding) ...[
                nameField,
                Padding(
                  padding: const EdgeInsets.only(top: Spacing.xs),
                  child: Text(
                    l10n.hermesConnectionNameHint,
                    style: AppTypography.bodySmallStyle.copyWith(
                      color: context.conduitTheme.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: Spacing.md),
              ],
              serverUrlField,
              Align(
                alignment: Alignment.centerLeft,
                child: TailscalePeerPickerButton(
                  enabled: !controller.operation.isBusy,
                  onPeerUrlSelected: (url) {
                    controller.url.text = url;
                    controller.markUrlChanged();
                  },
                ),
              ),
              if (controller.mode == HermesBackendMode.responsesApi) ...[
                const SizedBox(height: Spacing.md),
                apiKeyField,
              ] else if (controller.desktopAuthKind ==
                  HermesDesktopAuthKind.legacyToken) ...[
                const SizedBox(height: Spacing.md),
                desktopTokenField,
              ],
            ],
          ),
        ),
      if (controller.mode == HermesBackendMode.desktopGateway) ...[
        gap,
        HermesDesktopConnectionSection(
          controller: controller,
          savedConfig: _saved,
          editsActiveConnection: () => _editsActive,
          prepareSignIn: _prepareSignIn,
          testConnection: _testConnection,
          trackTokenWork: _trackTokenWork,
          signInFooter: widget.isOnboarding || editsActive
              ? null
              : l10n.hermesSignInActivatesConnection,
        ),
      ],
      gap,
      HermesTransportSection(controller: controller),
      if (controller.mode == HermesBackendMode.responsesApi) ...[
        gap,
        UtilityDisclosureSection(
          key: const ValueKey<String>('hermes-memory-key-disclosure'),
          title: l10n.hermesMemoryKeyTitle,
          subtitle: l10n.hermesMemoryKeyShortDescription,
          flat: !PlatformInfo.isIOS,
          useNativeSurface: PlatformInfo.isIOS,
          contentPadding: PlatformInfo.isIOS
              ? EdgeInsets.zero
              : const EdgeInsets.only(top: Spacing.md),
          expanded: controller.showMemoryKey,
          onChanged: controller.setShowMemoryKey,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AccessibleFormField(
                enabled: !controller.operation.isBusy,
                label: l10n.hermesMemoryKeyFieldLabel,
                hint: config.sessionKey == null || config.sessionKey!.isEmpty
                    ? l10n.hermesMemoryKeyPlaceholder
                    : l10n.hermesConfiguredReplacePlaceholder,
                obscureText: true,
                controller: controller.sessionKey,
                keyboardType: TextInputType.visiblePassword,
                textInputAction: TextInputAction.done,
                autocorrect: false,
                onChanged: (_) => controller.markSessionKeyChanged(),
                iosSettingsRow: PlatformInfo.isIOS,
              ),
              Padding(
                padding: PlatformInfo.isIOS
                    ? const EdgeInsets.fromLTRB(
                        Spacing.md,
                        Spacing.xs,
                        Spacing.md,
                        Spacing.md,
                      )
                    : const EdgeInsets.only(top: Spacing.sm),
                child: Text(
                  l10n.hermesMemoryKeyDescription,
                  style: AppTypography.bodySmallStyle.copyWith(
                    color: context.conduitTheme.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
      if (!widget.isOnboarding && !_addingInSheet && existing) ...[
        gap,
        InsetGroupedList(
          useNativeSurface: PlatformInfo.isIOS,
          children: [
            UtilityRow(
              key: const ValueKey<String>('hermes-delete-connection'),
              title: l10n.delete,
              titleFontWeight: PlatformInfo.isIOS ? FontWeight.w400 : null,
              destructive: true,
              enabled: !controller.operation.isBusy && !_switching,
              onTap: _delete,
            ),
          ],
        ),
      ],
    ];

    if (_embedded) {
      final busy = controller.operation.isBusy || _switching;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ...content,
          const SizedBox(height: Spacing.lg),
          ConnectionAttemptBanner(state: controller.attempt),
          if (controller.attempt.isVisible) const SizedBox(height: Spacing.sm),
          ConduitButton(
            key: const ValueKey<String>('hermes-sheet-submit'),
            text: _addingInSheet ? l10n.hermesConnectAction : l10n.save,
            isFullWidth: true,
            isLoading: busy,
            onPressed: draftUsable && !busy
                ? (_addingInSheet ? _connectInSheet : _saveInSheet)
                : null,
          ),
        ],
      );
    }

    return UtilityPageScaffold.auth(
      title: l10n.backendChooserHermesTitle,
      backNavigation: back,
      bottomAction: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ConnectionAttemptBanner(state: controller.attempt),
          if (controller.attempt.isVisible) const SizedBox(height: Spacing.sm),
          ConduitButton(
            text: l10n.hermesConnectAction,
            isFullWidth: true,
            isLoading:
                controller.operation == HermesConnectionOperation.finishing,
            onPressed: draftUsable ? _finishOnboarding : null,
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: content,
      ),
    );
  }
}
