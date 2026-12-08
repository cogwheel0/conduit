import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';
import 'package:conduit_core/features/tailscale/providers/tailscale_providers.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../core/services/native_sheet_bridge.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/adaptive_selection_sheet.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../../settings/pages/tailscale_settings_pages.dart';

const _configureTailscaleOptionId = '__tailscale_configure__';

/// Opens a sheet listing discovered Tailscale devices and returns the selected
/// peer's [TailscalePeer.preferredServerUrl] (`https://<MagicDNS-FQDN>`,
/// falling back to `http://<Tailscale-IP>`).
///
/// On iOS, presents native UIKit sheets (`presentOptionsSelector` for devices,
/// and the native Tailscale settings sheet when disconnected or configuring).
Future<String?> showTailscalePeerPicker(
  BuildContext context,
  WidgetRef ref,
) async {
  final notifier = ref.read(tailscaleControllerProvider.notifier);
  await notifier.bootstrap();
  if (ref.read(tailscaleControllerProvider).status.isConnected) {
    unawaited(notifier.refreshStatus());
  }
  if (!context.mounted) return null;

  if (PlatformInfo.isIOS) {
    final l10n = AppLocalizations.of(context)!;
    final container = ProviderScope.containerOf(context, listen: false);
    final status = ref.read(tailscaleControllerProvider).status;
    final peers = status.peers
        .where((peer) => peer.preferredServerUrl != null)
        .toList(growable: false);

    if (!status.isConnected || peers.isEmpty) {
      final presented = await presentStandaloneTailscaleNativeSheet(
        container,
        l10n,
      );
      if (presented || !context.mounted) return null;
    } else {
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
      if (picked == _configureTailscaleOptionId) {
        await presentStandaloneTailscaleNativeSheet(container, l10n);
        return null;
      }
      return picked;
    }
  }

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
  });

  final ValueChanged<String> onPeerUrlSelected;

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
      onPressed: () async {
        final url = await showTailscalePeerPicker(context, ref);
        if (url != null && url.isNotEmpty) {
          onPeerUrlSelected(url);
        }
      },
    );
  }
}

/// Reusable per-server Tailscale routing override control (`Automatic` /
/// `Always` / `Direct only`) for Open WebUI, LibreChat, Direct Connections,
/// and Hermes forms.
class TailscaleServerRoutingSelector extends StatelessWidget {
  const TailscaleServerRoutingSelector({
    super.key,
    required this.value,
    required this.onChanged,
  });

  final ServerTailscaleRouting value;
  final ValueChanged<ServerTailscaleRouting> onChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final theme = context.conduitTheme;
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
          segments: [
            AdaptiveSegment(
              value: ServerTailscaleRouting.auto,
              label: Text(l10n.tailscaleServerRoutingAuto),
            ),
            AdaptiveSegment(
              value: ServerTailscaleRouting.always,
              label: Text(l10n.tailscaleServerRoutingAlways),
            ),
            AdaptiveSegment(
              value: ServerTailscaleRouting.never,
              label: Text(l10n.tailscaleServerRoutingNever),
            ),
          ],
        ),
      ],
    );
  }
}
