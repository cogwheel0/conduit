import 'dart:async';

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';

import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_dropdown_field.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/utility_components.dart';
import '../controllers/hermes_connection_controller.dart';

import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_connection_coordinator.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/providers/host_ports.dart';

import 'hermes_dashboard_auth_page.dart';

class HermesDesktopConnectionSection extends ConsumerStatefulWidget {
  const HermesDesktopConnectionSection({
    super.key,
    required this.controller,
    required this.savedConfig,
    required this.editsActiveConnection,
    required this.prepareSignIn,
    required this.testConnection,
    required this.trackTokenWork,
    this.signInFooter,
  });

  final HermesConnectionController controller;

  /// The saved connection being edited, which drafts are compared against.
  final HermesConfig Function() savedConfig;

  /// Whether that connection is the active one, whose live client and
  /// credential writer this section may use.
  final bool Function() editsActiveConnection;

  /// Saves the draft and makes its connection active; sign-in writes tokens
  /// through the live connection. Resolves false when that failed.
  final Future<bool> Function() prepareSignIn;
  final Future<void> Function() testConnection;

  /// Receives work that can rotate an inactive connection's stored tokens,
  /// so that switching to the connection can wait for the replacements.
  final void Function(Future<void> work) trackTokenWork;

  /// Shown under the sign-in options, e.g. that signing in activates the
  /// connection.
  final String? signInFooter;

  @override
  ConsumerState<HermesDesktopConnectionSection> createState() =>
      _HermesDesktopConnectionSectionState();
}

class _HermesDesktopConnectionSectionState
    extends ConsumerState<HermesDesktopConnectionSection> {
  // Setup runs before the live Hermes client exists, so temporary clients
  // need the same host capabilities as the enabled client.
  HermesDesktopConnectionCoordinator get _desktopConnection =>
      HermesDesktopConnectionCoordinator(
        openExternalUrl: ref.read(openExternalUrlProvider),
        browserAuth: ref.read(browserAuthPortProvider),
        dashboardBridgeFactory: ref.read(
          hostHermesDashboardBridgeFactoryProvider,
        ),
      );
  List<String> _profiles = const [];
  String? _profilesError;
  bool _profilesLoading = false;
  String? _lastOrigin;
  String? _lastProfileIdentity;
  final Object _credentialIdentitySalt = Object();
  int _recommendationEpoch = 0;
  int _profileEpoch = 0;

  HermesConnectionController get _controller => widget.controller;

  @override
  void initState() {
    super.initState();
    _lastOrigin = HermesConfig.connectionEndpoint(_controller.url.text);
    _lastProfileIdentity = _profileIdentity(
      _controller.buildDraft(widget.savedConfig()).config,
    );
    _controller.addListener(_handleDraftChanged);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      unawaited(_recommendAuthForNewConnection());
      unawaited(_loadProfiles());
    });
  }

  @override
  void dispose() {
    _controller.removeListener(_handleDraftChanged);
    super.dispose();
  }

  void _handleDraftChanged() {
    final origin = HermesConfig.connectionEndpoint(_controller.url.text);
    if (origin != _lastOrigin) {
      _lastOrigin = origin;
      _recommendationEpoch++;
      unawaited(_recommendAuthForNewConnection(force: true));
    }
    final identity = _profileIdentity(
      _controller.buildDraft(widget.savedConfig()).config,
    );
    if (identity != _lastProfileIdentity) {
      _lastProfileIdentity = identity;
      _profileEpoch++;
      setState(() {
        _profiles = const [];
        _profilesError = null;
      });
      unawaited(_loadProfiles(force: true));
    }
  }

  String _authDraftIdentity(HermesConfig config) {
    final headers = config.accessHeaders.entries.toList()
      ..sort(
        (left, right) =>
            left.key.toLowerCase().compareTo(right.key.toLowerCase()),
      );
    final legacyMarker =
        config.desktopAuthKind == HermesDesktopAuthKind.legacyToken
        ? Object.hash(
            _credentialIdentitySalt,
            config.desktopCredentials?.legacyToken,
          )
        : 0;
    return '${HermesConfig.connectionEndpoint(config.baseUrl)}\u0000'
        '${config.desktopAuthKind.name}\u0000'
        '$legacyMarker\u0000'
        '${headers.map((entry) => '${entry.key.toLowerCase()}=${entry.value}').join('\u0000')}';
  }

  /// What a profile listing answers for: the sign-in, and the route it goes
  /// by, since one listed over the old route is no answer for the new.
  String _profileIdentity(HermesConfig config) =>
      '${_authDraftIdentity(config)}\u0000${config.tailscaleRouting.name}';

  Future<void> _loadProfiles({bool force = false}) async {
    if (_profilesLoading && !force) return;
    final saved = widget.savedConfig();
    final draft = _controller.buildDraft(saved);
    // A load this draft cut short has no say any more (its epoch moved on),
    // so the button it spun is freed here.
    switch (hermesProfileListBlocker(draft.config)) {
      case HermesProfileListIssue.noUrl:
        if (!mounted) return;
        setState(() {
          _profilesLoading = false;
          _profilesError = 'Enter the Hermes server URL first.';
        });
        return;
      // Listing profiles sends the draft's credentials, which go unencrypted
      // only once Test, Save or sign-in has asked.
      case HermesProfileListIssue.testFirst:
        if (!mounted) return;
        setState(() {
          _profiles = const [];
          _profilesLoading = false;
          _profilesError =
              'Test the connection, then refresh the profile list.';
        });
        return;
      case _:
        break;
    }
    final identity = _profileIdentity(draft.config);
    final editsActive = widget.editsActiveConnection();
    // A token refresh while listing profiles must land with the connection it
    // belongs to, active or not, and only over the tokens this client holds.
    // The write is rejected once the draft no longer matches. A client of
    // its own (over another route than the live one, say) takes turns
    // renewing with the connection's other clients while it still matches.
    final tokens = ref
        .read(hermesConfigProvider.notifier)
        .tokenAccessFor(saved);
    final sharesTokens = hermesDesktopConnectionMatches(saved, draft.config);
    final epoch = ++_profileEpoch;
    if (!mounted) return;
    setState(() {
      _profilesLoading = true;
      _profilesError = null;
    });
    try {
      final live = editsActive ? ref.read(hermesApiServiceProvider) : null;
      final loading = _desktopConnection.profiles(
        draft.config.copyWith(enabled: true),
        service: switch (live) {
          final HermesDesktopApiService service
              when hermesDesktopConnectionMatches(saved, draft.config) &&
                  hermesDesktopClientServes(service.config, draft.config) =>
            service,
          _ => null,
        },
        // Judged against the connection as it was read above, not read
        // again: the refresh can land after the editor closed, when the page
        // can no longer be asked, and the writer itself refuses once that
        // connection changes.
        onCredentialsChanged: (credentials) async {
          if (!sharesTokens) {
            throw StateError(
              'Save the Hermes server before refreshing its sign-in.',
            );
          }
          await tokens.write(credentials);
        },
        readStoredTokens: sharesTokens ? tokens.read : null,
        guardTokens: sharesTokens ? tokens.guard : null,
      );
      if (!editsActive && saved.desktopCredentials?.nativeTokens != null) {
        widget.trackTokenWork(loading);
      }
      final profiles = await loading;
      // A closed editor has nothing to show them in, and its page can no
      // longer be asked for the saved connection.
      if (!mounted) return;
      final current = _controller.buildDraft(widget.savedConfig()).config;
      if (epoch != _profileEpoch || _profileIdentity(current) != identity) {
        return;
      }
      final shown = hermesProfileAfterRefresh(
        profiles,
        _controller.desktopProfile,
      );
      if (shown != _controller.desktopProfile) {
        _controller.setDesktopProfile(shown);
      }
      setState(() {
        _profiles = profiles;
        _profilesError = profiles.isEmpty
            ? 'No Hermes profiles were returned.'
            : null;
      });
    } catch (_) {
      if (!mounted) return;
      final current = _controller.buildDraft(widget.savedConfig()).config;
      if (epoch == _profileEpoch && _profileIdentity(current) == identity) {
        setState(() {
          _profilesError = 'Sign in, then refresh the profile list.';
        });
      }
    } finally {
      if (mounted && epoch == _profileEpoch) {
        setState(() => _profilesLoading = false);
      }
    }
  }

  Future<void> _recommendAuthForNewConnection({bool force = false}) async {
    final saved = widget.savedConfig();
    if (!force && saved.mode == HermesBackendMode.desktopGateway) return;
    final draft = _controller.buildDraft(saved).config.copyWith(enabled: true);
    if (HermesConfig.connectionOrigin(draft.baseUrl) == null) return;
    // Not unencrypted unasked: the access headers go with the probe.
    if (!draft.mayUsePlainHttp) return;
    final identity = _authDraftIdentity(draft);
    final epoch = ++_recommendationEpoch;
    try {
      final recommended = await _desktopConnection.recommendedAuth(draft);
      final current = _controller
          .buildDraft(widget.savedConfig())
          .config
          .copyWith(enabled: true);
      if (mounted &&
          epoch == _recommendationEpoch &&
          _authDraftIdentity(current) == identity) {
        _controller.setDesktopAuthKind(recommended);
      }
    } catch (_) {
      // Connection testing will surface the actionable server error.
    }
  }

  Future<void> _signInNative() async {
    if (!await widget.prepareSignIn()) return;
    final saved = ref.read(hermesConfigProvider);
    if (saved.mode != HermesBackendMode.desktopGateway) return;
    final writeCredentials = ref
        .read(hermesConfigProvider.notifier)
        .nativeCredentialsWriter();
    try {
      final live = ref.read(hermesApiServiceProvider);
      final signedIn = await _desktopConnection.signInNative(
        saved.copyWith(enabled: true),
        onCredentialsChanged: writeCredentials,
        service: live is HermesDesktopApiService ? live : null,
      );
      if (signedIn && mounted) {
        await _loadProfiles();
        await widget.testConnection();
      }
    } catch (error) {
      DebugLogger.warning(
        'Native Hermes sign-in failed',
        scope: 'hermes/desktop/auth',
        data: {'errorType': error.runtimeType.toString()},
      );
      _controller.reportFailure(
        'Hermes sign-in failed or was cancelled. Check that native PKCE is enabled and try again.',
      );
    }
  }

  Future<void> _signInDashboard() async {
    if (!await widget.prepareSignIn() || !mounted) return;
    final config = ref.read(hermesConfigProvider);
    final signedIn = await HermesDashboardAuthPage.open(
      context,
      config.copyWith(enabled: true),
    );
    if (mounted && signedIn) {
      ref.invalidate(hermesDesktopModelsProvider);
      await _loadProfiles();
      await widget.testConnection();
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final gatewayStopped =
        ref
            .watch(hermesServerStatusProvider)
            .asData
            ?.value['gateway_running'] ==
        false;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (gatewayStopped) ...[
          UtilityStatusBanner(
            message: l10n.hermesGatewayStopped,
            tone: UtilityStatusTone.warning,
          ),
          SizedBox(height: PlatformInfo.isIOS ? Spacing.md : Spacing.lg),
        ],
        InsetGroupedSection(
          title: l10n.hermesProfile,
          footer: _profilesError,
          flat: !PlatformInfo.isIOS,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AdaptiveDropdownField<String>(
                value: _controller.desktopProfile,
                options: {_controller.desktopProfile, ..._profiles}
                    .map(
                      (profile) => AdaptiveDropdownOption<String>(
                        value: profile,
                        label: profile,
                      ),
                    )
                    .toList(growable: false),
                onChanged: _controller.operation.isBusy
                    ? null
                    : _controller.setDesktopProfile,
                decoration: InputDecoration(labelText: l10n.hermesProfileLabel),
                nativeTitle: l10n.hermesProfile,
              ),
              const SizedBox(height: Spacing.sm),
              ConduitButton(
                text: l10n.hermesRefreshProfiles,
                isSecondary: true,
                isLoading: _profilesLoading,
                onPressed: _profilesLoading ? null : _loadProfiles,
              ),
            ],
          ),
        ),
        SizedBox(height: PlatformInfo.isIOS ? Spacing.md : Spacing.lg),
        InsetGroupedSection(
          title: l10n.hermesDesktopAuthentication,
          footer:
              _controller.desktopAuthKind ==
                  HermesDesktopAuthKind.dashboardCookie
              ? [
                  l10n.hermesDashboardAuthHelp,
                  ?widget.signInFooter,
                ].join('\n\n')
              : _controller.desktopAuthKind == HermesDesktopAuthKind.nativePkce
              ? [
                  l10n.hermesNativeSignInHelp,
                  ?widget.signInFooter,
                ].join('\n\n')
              : null,
          flat: !PlatformInfo.isIOS,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              AdaptiveSegmentedControl(
                key: const ValueKey<String>('hermes-desktop-auth-selector'),
                semanticLabel: l10n.hermesDesktopAuthentication,
                labels: [
                  l10n.hermesAuthLegacy,
                  l10n.hermesAuthNative,
                  l10n.hermesAuthDashboard,
                ],
                selectedIndex: _controller.desktopAuthKind.index,
                enabled: !_controller.operation.isBusy,
                onValueChanged: (index) => _controller.setDesktopAuthKind(
                  HermesDesktopAuthKind.values[index],
                ),
              ),
              if (_controller.desktopAuthKind ==
                  HermesDesktopAuthKind.nativePkce) ...[
                const SizedBox(height: Spacing.md),
                ConduitButton(
                  key: const ValueKey<String>('hermes-native-sign-in'),
                  text: l10n.hermesNativeSignIn,
                  isSecondary: true,
                  isFullWidth: true,
                  onPressed: _controller.operation.isBusy
                      ? null
                      : _signInNative,
                ),
              ],
              if (_controller.desktopAuthKind ==
                  HermesDesktopAuthKind.dashboardCookie) ...[
                const SizedBox(height: Spacing.md),
                ConduitButton(
                  key: const ValueKey<String>('hermes-dashboard-sign-in'),
                  text: l10n.hermesDashboardSignIn,
                  isSecondary: true,
                  isFullWidth: true,
                  onPressed: _controller.operation.isBusy
                      ? null
                      : _signInDashboard,
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
