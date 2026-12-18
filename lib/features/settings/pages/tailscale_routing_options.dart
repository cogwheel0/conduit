import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

import '../../../core/services/native_sheet_bridge.dart';

/// Reusable per-server Tailscale routing options (`Automatic` / `Always` /
/// `Direct only`) for native Settings sheets (Direct, Hermes). Without the
/// Tailscale library ([tailscaleInBuild] false), `Always` is shown but
/// cannot be chosen.
List<NativeSheetOptionConfig> tailscaleServerRoutingOptions(
  AppLocalizations l10n, {
  bool tailscaleInBuild = true,
}) => [
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.auto.storageValue,
    label: l10n.tailscaleServerRoutingAuto,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.always.storageValue,
    label: l10n.tailscaleServerRoutingAlways,
    enabled: tailscaleInBuild,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.never.storageValue,
    label: l10n.tailscaleServerRoutingNever,
  ),
];

/// The line under a server's Tailscale routing: why `Always` can't
/// be chosen in a build without Tailscale, or what `Always` does when it is
/// the choice; null otherwise.
String? tailscaleServerRoutingFooter(
  AppLocalizations l10n, {
  required ServerTailscaleRouting routing,
  required bool tailscaleInBuild,
}) {
  if (!tailscaleInBuild) return l10n.tailscaleUnavailableDescription;
  if (routing == ServerTailscaleRouting.always) return l10n.tailscaleAlwaysNote;
  return null;
}
