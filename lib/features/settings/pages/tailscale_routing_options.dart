import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/tailscale/models/tailscale_models.dart';

import '../../../core/services/native_sheet_bridge.dart';

/// Reusable per-server Tailscale routing options (`Automatic` / `Always` /
/// `Direct only`) for native Settings sheets (Open WebUI, Direct, Hermes).
List<NativeSheetOptionConfig> tailscaleServerRoutingOptions(
  AppLocalizations l10n,
) => [
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.auto.storageValue,
    label: l10n.tailscaleServerRoutingAuto,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.always.storageValue,
    label: l10n.tailscaleServerRoutingAlways,
  ),
  NativeSheetOptionConfig(
    id: ServerTailscaleRouting.never.storageValue,
    label: l10n.tailscaleServerRoutingNever,
  ),
];
