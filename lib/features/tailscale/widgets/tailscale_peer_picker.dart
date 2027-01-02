import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_selection_sheet.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../settings/pages/tailscale_routing_options.dart';

const _configureTailscaleOptionId = '__tailscale_configure__';

/// Opens a sheet listing discovered Tailscale devices and returns the selected
/// peer's [TailscalePeer.preferredServerUrl] (`https://<MagicDNS-FQDN>`,
/// falling back to `http://<Tailscale-IP>`).
///
/// On iOS, presents the native device list (`presentOptionsSelector`), and
/// opens the Tailscale settings page when disconnected or configuring: the
/// settings need live controls, which a sheet opened outside Settings lacks.
Future<String?> showTailscalePeerPicker(
  BuildContext context,
  WidgetRef ref,
) async {
  final notifier = ref.read(tailscaleControllerProvider.notifier);
  await notifier.bootstrap();
  if (!context.mounted) return null;
  final connected = ref.read(tailscaleControllerProvider).status.isConnected;

  if (PlatformInfo.isIOS) {
    // The native list is fixed once shown, so it waits for the refreshed
    // peers; the Flutter sheet below follows them as they arrive.
    if (connected) {
      try {
        await notifier.refreshStatus();
      } catch (error) {
        DebugLogger.warning(
          'peer-refresh-failed',
          scope: 'tailscale/picker',
          data: {'errorType': error.runtimeType.toString()},
        );
      }
      if (!context.mounted) return null;
    }
    final l10n = AppLocalizations.of(context)!;
    final status = ref.read(tailscaleControllerProvider).status;
    final peers = status.peers
        .where((peer) => peer.preferredServerUrl != null)
        .toList(growable: false);

    if (!status.isConnected || peers.isEmpty) {
      unawaited(context.pushNamed<void>(RouteNames.tailscale));
      return null;
    }
    final options = <NativeSheetOptionConfig>[
      for (final peer in peers)
        NativeSheetOptionConfig(
          id: peer.preferredServerUrl!,
          label: peer.displayName,
          subtitle: [
            if (peer.dnsName.isNotEmpty) peer.dnsName,
            if (peer.primaryIp != null) peer.primaryIp!,
            if (peer.os.isNotEmpty) peer.os,
            peer.online
                ? l10n.tailscaleDeviceOnline
                : l10n.tailscaleDeviceOffline,
          ].join(' · '),
          sfSymbol: peer.online ? 'circle.fill' : 'circle',
        ),
      NativeSheetOptionConfig(
        id: _configureTailscaleOptionId,
        label: l10n.tailscaleConfigureButton,
        sfSymbol: 'gearshape',
      ),
    ];
    final picked = await NativeSheetBridge.instance.presentOptionsSelector(
      title: l10n.tailscalePickDeviceTitle,
      subtitle: status.tailnetName,
      options: options,
      searchable: peers.length > 5,
    );
    if (picked != _configureTailscaleOptionId) return picked;
    if (context.mounted) {
      unawaited(context.pushNamed<void>(RouteNames.tailscale));
    }
    return null;
  }

  if (connected) unawaited(notifier.refreshStatus());
  return showAdaptiveSelectionSheet<String>(
    context: context,
    builder: (sheetContext) => const _TailscalePeerPickerSheet(),
  );
}

class _TailscalePeerPickerSheet extends ConsumerWidget {
  const _TailscalePeerPickerSheet();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final snapshot = ref.watch(tailscaleControllerProvider);
    final status = snapshot.status;
    final peers = status.peers
        .where((peer) => peer.preferredServerUrl != null)
        .toList(growable: false);

    if (!status.isConnected) {
      return AdaptiveSelectionSheet(
        title: l10n.tailscalePickDeviceTitle,
        description: status.nativeAvailable
            ? l10n.tailscaleNotConnectedPrompt
            : l10n.tailscaleUnavailableDescription,
        itemCount: 0,
        itemBuilder: (_, _) => const SizedBox.shrink(),
        bottom: status.nativeAvailable
            ? Padding(
                padding: const EdgeInsets.only(top: Spacing.sm),
                child: AdaptiveButton(
                  label: l10n.tailscaleConfigureButton,
                  style: AdaptiveButtonStyle.filled,
                  onPressed: () {
                    Navigator.of(context).pop();
                    context.pushNamed<void>(RouteNames.tailscale);
                  },
                ),
              )
            : null,
      );
    }

    return AdaptiveSelectionSheet(
      title: l10n.tailscalePickDeviceTitle,
      description: peers.isEmpty ? l10n.tailscaleDevicesEmpty : status.tailnetName,
      itemCount: peers.length,
      itemBuilder: (itemContext, index) {
        final peer = peers[index];
        final subtitleParts = <String>[
          if (peer.dnsName.isNotEmpty) peer.dnsName,
          if (peer.primaryIp != null) peer.primaryIp!,
          if (peer.os.isNotEmpty) peer.os,
        ];
        return AdaptiveListTile(
          leading: Container(
            width: 10,
            height: 10,
            decoration: BoxDecoration(
              color: peer.online ? theme.success : theme.textSecondary,
              shape: BoxShape.circle,
            ),
          ),
          title: Text(peer.displayName),
          subtitle: Text(subtitleParts.join(' · ')),
          trailing: Text(
            peer.online
                ? l10n.tailscaleDeviceOnline
                : l10n.tailscaleDeviceOffline,
            style: TextStyle(
              fontSize: AppTypography.labelSmall,
              color: peer.online ? theme.success : theme.textSecondary,
            ),
          ),
          onTap: () => Navigator.of(itemContext).pop(peer.preferredServerUrl),
        );
      },
      bottom: Padding(
        padding: const EdgeInsets.only(top: Spacing.xs),
        child: AdaptiveButton(
          label: l10n.tailscaleConfigureButton,
          style: AdaptiveButtonStyle.plain,
          onPressed: () {
            Navigator.of(context).pop();
            context.pushNamed<void>(RouteNames.tailscale);
          },
        ),
      ),
    );
  }
}

/// Compact button for Add/Edit Server forms that opens the Tailnet device
/// picker (or Tailscale setup when not yet connected).
class TailscalePeerPickerButton extends ConsumerWidget {
  const TailscalePeerPickerButton({
    super.key,
    required this.onPeerUrlSelected,
    this.enabled = true,
  });

  final ValueChanged<String> onPeerUrlSelected;

  /// False while the form checks or saves the address it holds, which a
  /// picked device would change underneath it.
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final snapshot = ref.watch(tailscaleControllerProvider);
    if (!snapshot.status.nativeAvailable) {
      return const SizedBox.shrink();
    }
    return AdaptiveButton(
      label: l10n.tailscalePickDevice,
      style: AdaptiveButtonStyle.plain,
      size: AdaptiveButtonSize.small,
      onPressed: enabled
          ? () async {
              final url = await showTailscalePeerPicker(context, ref);
              if (!context.mounted) return;
              // The form as it is now, not as it was when the picker opened:
              // it may have started checking or saving its address since.
              final current = context.widget as TailscalePeerPickerButton;
              if (!current.enabled) return;
              if (url != null && url.isNotEmpty) {
                current.onPeerUrlSelected(url);
              }
            }
          : null,
    );
  }
}

/// Reusable per-server Tailscale routing override control (`Automatic` /
/// `Always` / `Direct only`) for Open WebUI, LibreChat, Direct Connections,
/// and Hermes forms. Without the Tailscale library, `Always` is shown but
/// cannot be chosen; a note under it says why, or what `Always` does. With no
/// [onChanged] the value is shown and none can be chosen.
class TailscaleServerRoutingSelector extends ConsumerWidget {
  const TailscaleServerRoutingSelector({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final ServerTailscaleRouting value;
  final ValueChanged<ServerTailscaleRouting>? onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
    final inBuild = ref.watch(
      tailscaleControllerProvider.select(
        (snapshot) => snapshot.status.nativeAvailable,
      ),
    );
    final footer = tailscaleServerRoutingFooter(
      l10n,
      routing: value,
      tailscaleInBuild: inBuild,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          l10n.tailscaleServerRoutingLabel,
          style: TextStyle(
            fontSize: AppTypography.bodySmall,
            fontWeight: FontWeight.w500,
            color: theme.textSecondary,
          ),
        ),
        const SizedBox(height: Spacing.xs),
        AdaptiveValueSegmentedControl<ServerTailscaleRouting>(
          value: value,
          onChanged: onChanged,
          semanticLabel: l10n.tailscaleServerRoutingLabel,
          segments: [
            AdaptiveSegment(
              value: ServerTailscaleRouting.auto,
              label: Text(l10n.tailscaleServerRoutingAuto),
            ),
            AdaptiveSegment(
              value: ServerTailscaleRouting.always,
              label: Text(l10n.tailscaleServerRoutingAlways),
              // A saved Always stays shown; once left, it can't be chosen.
              enabled: inBuild || value == ServerTailscaleRouting.always,
            ),
            AdaptiveSegment(
              value: ServerTailscaleRouting.never,
              label: Text(l10n.tailscaleServerRoutingNever),
            ),
          ],
        ),
        if (footer != null) ...[
          const SizedBox(height: Spacing.xs),
          Text(
            footer,
            style: TextStyle(
              fontSize: AppTypography.bodySmall,
              color: theme.textSecondary,
            ),
          ),
        ],
      ],
    );
  }
}
