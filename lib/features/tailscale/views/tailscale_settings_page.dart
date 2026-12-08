import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';

/// Settings screen for Conduit's embedded userspace Tailscale (`tsnet`) node.
class TailscaleSettingsPage extends ConsumerStatefulWidget {
  const TailscaleSettingsPage({super.key});

  @override
  ConsumerState<TailscaleSettingsPage> createState() =>
      _TailscaleSettingsPageState();
}

class _TailscaleSettingsPageState extends ConsumerState<TailscaleSettingsPage> {
  final _authKeyController = TextEditingController();
  final _controlUrlController = TextEditingController();
  final _hostnameController = TextEditingController();

  bool _seeded = false;
  bool _saving = false;
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    unawaited(
      ref.read(tailscaleControllerProvider.notifier).bootstrap().then((_) {
        if (!mounted) return;
        _seedFields(ref.read(tailscaleControllerProvider).config);
      }),
    );
  }

  void _seedFields(TailscaleConfig config) {
    if (_seeded) return;
    _seeded = true;
    _controlUrlController.text = config.controlUrl;
    _hostnameController.text = config.hostname;
  }

  @override
  void dispose() {
    _authKeyController.dispose();
    _controlUrlController.dispose();
    _hostnameController.dispose();
    super.dispose();
  }

  Future<void> _saveSettings() async {
    if (_saving) return;
    setState(() => _saving = true);
    try {
      final authKeyInput = _authKeyController.text.trim();
      await ref.read(tailscaleControllerProvider.notifier).updateConfig(
        controlUrl: _controlUrlController.text.trim(),
        hostname: _hostnameController.text.trim(),
        authKey: authKeyInput.isNotEmpty ? authKeyInput : null,
      );
      if (authKeyInput.isNotEmpty) {
        _authKeyController.clear();
      }
      if (!mounted) return;
      final l10n = AppLocalizations.of(context)!;
      AdaptiveSnackBar.show(
        context,
        message: l10n.tailscaleSettingsSaved,
        type: AdaptiveSnackBarType.success,
      );
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _clearAuthKey() async {
    await ref
        .read(tailscaleControllerProvider.notifier)
        .updateConfig(clearAuthKey: true);
    _authKeyController.clear();
  }

  Future<void> _refresh() async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      await ref.read(tailscaleControllerProvider.notifier).refreshStatus();
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _confirmSignOut() async {
    final l10n = AppLocalizations.of(context)!;
    await AdaptiveAlertDialog.show(
      context: context,
      title: l10n.tailscaleSignOutConfirmTitle,
      message: l10n.tailscaleSignOutConfirmMessage,
      actions: [
        AlertAction(
          title: l10n.cancel,
          style: AlertActionStyle.cancel,
          onPressed: () {},
        ),
        AlertAction(
          title: l10n.tailscaleSignOutButton,
          style: AlertActionStyle.destructive,
          onPressed: () {
            unawaited(ref.read(tailscaleControllerProvider.notifier).logout());
          },
        ),
      ],
    );
  }

  Future<void> _openAuthUrl(String url) async {
    final uri = Uri.tryParse(url);
    if (uri == null) return;
    await ref.read(openExternalUrlProvider).open(uri);
  }

  Future<void> _copyText(String text, String confirmation) async {
    await Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    AdaptiveSnackBar.show(
      context,
      message: confirmation,
      type: AdaptiveSnackBarType.info,
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final snapshot = ref.watch(tailscaleControllerProvider);
    final config = snapshot.config;
    final status = snapshot.status;

    if (snapshot.initialized && !_seeded) {
      _seedFields(config);
    }

    final statusMeta = _statusDisplay(status.state, l10n, theme);

    return AdaptiveScaffold(
      appBar: AdaptiveAppBar(
        title: l10n.tailscaleTitle,
        actions: [
          if (config.enabled && status.nativeAvailable)
            AdaptiveAppBarAction(
              iosSymbol: 'arrow.clockwise',
              title: l10n.retry,
              onPressed: _refreshing ? null : _refresh,
            ),
        ],
      ),
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.all(Spacing.md),
          children: [
            _buildStatusCard(context, l10n, theme, config, status, statusMeta),
            const SizedBox(height: Spacing.md),
            if (status.authUrl != null && status.authUrl!.isNotEmpty) ...[
              _buildAuthPromptCard(context, l10n, theme, status.authUrl!),
              const SizedBox(height: Spacing.md),
            ],
            _buildRoutingSection(context, l10n, theme, config, status),
            const SizedBox(height: Spacing.md),
            _buildAuthAndNodeSection(context, l10n, theme, config, status),
            const SizedBox(height: Spacing.md),
            if (status.isConnected) ...[
              _buildPeersSection(context, l10n, theme, status),
              const SizedBox(height: Spacing.md),
            ],
            if (config.enabled || status.isConnected || config.hasAuthKey)
              AdaptiveButton(
                label: l10n.tailscaleSignOutButton,
                style: AdaptiveButtonStyle.plain,
                textColor: theme.error,
                onPressed: _confirmSignOut,
              ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.tailscalePrivacyNote,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildStatusCard(
    BuildContext context,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    TailscaleConfig config,
    TailscaleStatus status,
    ({String label, Color color}) statusMeta,
  ) {
    return AdaptiveCard(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: statusMeta.color,
                    shape: BoxShape.circle,
                  ),
                ),
                const SizedBox(width: Spacing.sm),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.tailscaleEnableLabel,
                        style: TextStyle(
                          fontSize: AppTypography.bodyLarge,
                          fontWeight: FontWeight.w600,
                          color: theme.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        statusMeta.label,
                        style: TextStyle(
                          fontSize: AppTypography.bodySmall,
                          color: statusMeta.color,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
                if (status.state == TailscaleConnectionState.starting ||
                    status.state == TailscaleConnectionState.connecting ||
                    status.state == TailscaleConnectionState.stopping)
                  const Padding(
                    padding: EdgeInsets.only(right: Spacing.sm),
                    child: SizedBox(
                      width: 18,
                      height: 18,
                      child: AdaptiveProgressIndicator(),
                    ),
                  ),
                AdaptiveSwitch(
                  value: config.enabled,
                  onChanged: status.nativeAvailable
                      ? (value) {
                          unawaited(
                            ref
                                .read(tailscaleControllerProvider.notifier)
                                .updateConfig(enabled: value),
                          );
                        }
                      : null,
                ),
              ],
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              status.nativeAvailable
                  ? l10n.tailscaleEnableDescription
                  : l10n.tailscaleUnavailableDescription,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                color: theme.textSecondary,
              ),
            ),
            if (status.errorMessage != null &&
                status.errorMessage!.isNotEmpty) ...[
              const SizedBox(height: Spacing.sm),
              Text(
                status.errorMessage!,
                style: TextStyle(
                  fontSize: AppTypography.bodySmall,
                  color: theme.error,
                ),
              ),
            ],
            if (status.tailnetName != null || status.selfIp != null) ...[
              const SizedBox(height: Spacing.md),
              if (status.tailnetName != null)
                _InfoRow(
                  label: l10n.tailscaleTailnetLabel,
                  value: status.tailnetName!,
                ),
              if (status.selfIp != null) ...[
                const SizedBox(height: Spacing.xs),
                _InfoRow(
                  label: l10n.tailscaleIpLabel,
                  value: status.selfIp!,
                ),
              ],
              if (status.selfDnsName != null) ...[
                const SizedBox(height: Spacing.xs),
                _InfoRow(
                  label: l10n.tailscaleHostnameLabel,
                  value: status.selfDnsName!,
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildAuthPromptCard(
    BuildContext context,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    String authUrl,
  ) {
    return AdaptiveCard(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.tailscaleStatusNeedsLogin,
              style: TextStyle(
                fontSize: AppTypography.bodyLarge,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            AdaptiveButton(
              label: l10n.tailscaleSignInButton,
              style: AdaptiveButtonStyle.filled,
              onPressed: () => _openAuthUrl(authUrl),
            ),
            const SizedBox(height: Spacing.xs),
            AdaptiveButton(
              label: l10n.tailscaleCopySignInUrl,
              style: AdaptiveButtonStyle.plain,
              onPressed: () =>
                  _copyText(authUrl, l10n.tailscaleSignInUrlCopied),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRoutingSection(
    BuildContext context,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    TailscaleConfig config,
    TailscaleStatus status,
  ) {
    return AdaptiveCard(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.tailscaleRoutingSectionTitle,
              style: TextStyle(
                fontSize: AppTypography.bodyLarge,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            AdaptiveValueSegmentedControl<TailscaleRoutingMode>(
              value: config.routingMode,
              onChanged: (mode) {
                unawaited(
                  ref
                      .read(tailscaleControllerProvider.notifier)
                      .updateConfig(routingMode: mode),
                );
              },
              segments: [
                AdaptiveSegment(
                  value: TailscaleRoutingMode.smartAuto,
                  label: Text(l10n.tailscaleRoutingSmartAuto),
                ),
                AdaptiveSegment(
                  value: TailscaleRoutingMode.allTraffic,
                  label: Text(l10n.tailscaleRoutingAllTraffic),
                ),
              ],
            ),
            const SizedBox(height: Spacing.sm),
            Text(
              config.routingMode == TailscaleRoutingMode.smartAuto
                  ? l10n.tailscaleRoutingSmartAutoDescription
                  : l10n.tailscaleRoutingAllTrafficDescription,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                color: theme.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildAuthAndNodeSection(
    BuildContext context,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    TailscaleConfig config,
    TailscaleStatus status,
  ) {
    return AdaptiveCard(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              l10n.tailscaleAuthSectionTitle,
              style: TextStyle(
                fontSize: AppTypography.bodyLarge,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.tailscaleHostnameLabel,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                fontWeight: FontWeight.w500,
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            AdaptiveTextField(
              controller: _hostnameController,
              placeholder: l10n.tailscaleHostnameHint,
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.tailscaleControlUrlLabel,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                fontWeight: FontWeight.w500,
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            AdaptiveTextField(
              controller: _controlUrlController,
              placeholder: l10n.tailscaleControlUrlHint,
              keyboardType: TextInputType.url,
              autocorrect: false,
              enableSuggestions: false,
            ),
            const SizedBox(height: 4),
            Text(
              l10n.tailscaleControlUrlHelper,
              style: TextStyle(
                fontSize: AppTypography.labelSmall,
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: Spacing.md),
            Text(
              l10n.tailscaleAuthKeyLabel,
              style: TextStyle(
                fontSize: AppTypography.bodySmall,
                fontWeight: FontWeight.w500,
                color: theme.textSecondary,
              ),
            ),
            const SizedBox(height: Spacing.xs),
            AdaptiveTextField(
              controller: _authKeyController,
              placeholder: l10n.tailscaleAuthKeyHint,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
            ),
            if (config.hasAuthKey) ...[
              const SizedBox(height: Spacing.xs),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      l10n.tailscaleAuthKeySaved,
                      style: TextStyle(
                        fontSize: AppTypography.labelSmall,
                        color: theme.success,
                      ),
                    ),
                  ),
                  AdaptiveButton(
                    label: l10n.tailscaleClearAuthKey,
                    style: AdaptiveButtonStyle.plain,
                    size: AdaptiveButtonSize.small,
                    onPressed: _clearAuthKey,
                  ),
                ],
              ),
            ],
            const SizedBox(height: Spacing.md),
            AdaptiveButton(
              label: l10n.tailscaleSaveSettings,
              style: AdaptiveButtonStyle.filled,
              enabled: !_saving,
              onPressed: _saveSettings,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPeersSection(
    BuildContext context,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
    TailscaleStatus status,
  ) {
    return AdaptiveCard(
      child: Padding(
        padding: const EdgeInsets.all(Spacing.md),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.tailscaleDevicesSectionTitle,
              style: TextStyle(
                fontSize: AppTypography.bodyLarge,
                fontWeight: FontWeight.w600,
                color: theme.textPrimary,
              ),
            ),
            const SizedBox(height: Spacing.sm),
            if (status.peers.isEmpty)
              Text(
                l10n.tailscaleDevicesEmpty,
                style: TextStyle(
                  fontSize: AppTypography.bodySmall,
                  color: theme.textSecondary,
                ),
              )
            else
              for (final peer in status.peers)
                AdaptiveListTile(
                  title: Text(peer.displayName),
                  subtitle: Text(
                    peer.dnsName.isNotEmpty
                        ? peer.dnsName
                        : (peer.primaryIp ?? ''),
                  ),
                  leading: Container(
                    width: 10,
                    height: 10,
                    decoration: BoxDecoration(
                      color: peer.online ? theme.success : theme.textSecondary,
                      shape: BoxShape.circle,
                    ),
                  ),
                  trailing: Text(
                    peer.online
                        ? l10n.tailscaleDeviceOnline
                        : l10n.tailscaleDeviceOffline,
                    style: TextStyle(
                      fontSize: AppTypography.labelSmall,
                      color: peer.online ? theme.success : theme.textSecondary,
                    ),
                  ),
                  onTap: () {
                    final url = peer.preferredServerUrl;
                    if (url != null) {
                      unawaited(_copyText(url, l10n.tailscaleAddressCopied));
                    }
                  },
                ),
          ],
        ),
      ),
    );
  }

  ({String label, Color color}) _statusDisplay(
    TailscaleConnectionState state,
    AppLocalizations l10n,
    ConduitThemeExtension theme,
  ) {
    return switch (state) {
      TailscaleConnectionState.connected => (
        label: l10n.tailscaleStatusConnected,
        color: theme.success,
      ),
      TailscaleConnectionState.starting ||
      TailscaleConnectionState.connecting ||
      TailscaleConnectionState.stopping => (
        label: l10n.tailscaleStatusConnecting,
        color: theme.warning,
      ),
      TailscaleConnectionState.needsLogin => (
        label: l10n.tailscaleStatusNeedsLogin,
        color: theme.warning,
      ),
      TailscaleConnectionState.error => (
        label: l10n.tailscaleStatusError,
        color: theme.error,
      ),
      TailscaleConnectionState.unavailable => (
        label: l10n.tailscaleStatusUnavailable,
        color: theme.textSecondary,
      ),
      TailscaleConnectionState.disabled => (
        label: l10n.tailscaleStatusDisabled,
        color: theme.textSecondary,
      ),
    };
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    final theme = context.conduitTheme;
    return Row(
      children: [
        Text(
          label,
          style: TextStyle(
            fontSize: AppTypography.bodySmall,
            color: theme.textSecondary,
          ),
        ),
        const SizedBox(width: Spacing.sm),
        Expanded(
          child: Text(
            value,
            textAlign: TextAlign.end,
            style: TextStyle(
              fontSize: AppTypography.bodySmall,
              fontWeight: FontWeight.w500,
              color: theme.textPrimary,
            ),
          ),
        ),
      ],
    );
  }
}
