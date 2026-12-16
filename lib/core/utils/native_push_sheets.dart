import 'package:conduit_core/features/push/models/push_status.dart';
import 'package:conduit_core/features/push/models/push_target.dart';
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show LocalAlertsBackend;

import '../../features/push/widgets/push_target_actions.dart'
    show pushStatusText, pushTargetBusy, pushTargetNeedsAttention;
import '../../features/settings/pages/push_page_ids.dart';
import '../../l10n/app_localizations.dart';
import '../services/native_sheet_bridge.dart';

/// What the Push Notifications group says of the backends saved here that
/// no server pushes for, one line each; null when there are none.
String? localAlertsFooter(
  AppLocalizations l10n,
  List<LocalAlertsBackend> backends,
) => backends.isEmpty
    ? null
    : [
        for (final backend in backends)
          switch (backend) {
            LocalAlertsBackend.libreChat => l10n.pushLocalOnlyLibreChat,
            LocalAlertsBackend.direct => l10n.pushLocalOnlyDirect,
            LocalAlertsBackend.apple => l10n.pushLocalOnlyApple,
          },
      ].join('\n');

/// The list of push targets: each row says its status and opens the
/// target's page of Settings, which has the one-tap fixes.
NativeSheetDetailConfig buildNativePushTargetsDetail(
  AppLocalizations l10n,
  PushState push, {
  required String Function(PushTarget target) titleOf,
}) {
  NativeSheetItemConfig row(PushTargetState target) => NativeSheetItemConfig(
    id: pushTargetPageId(target.scope),
    title: titleOf(target.target),
    subtitle: pushStatusText(l10n, target),
    sfSymbol: pushTargetBusy(target)
        ? 'hourglass'
        : pushTargetNeedsAttention(target)
        ? 'exclamationmark.triangle'
        : target.status == PushStatus.on
        ? 'checkmark.circle'
        : 'bell.slash',
  );

  return NativeSheetDetailConfig(
    id: NativeSheetRoutes.pushTargets,
    title: l10n.accountsTitle,
    sections: [
      if (push.enabled && push.permissionDenied)
        NativeSheetSectionConfig(
          items: [
            NativeSheetItemConfig(
              id: 'push-permission-denied',
              title: l10n.pushStatusPermissionDenied,
              subtitle: l10n.pushExplainPermissionDenied,
              sfSymbol: 'bell.slash',
              kind: NativeSheetItemKind.info,
            ),
          ],
        ),
      NativeSheetSectionConfig(
        items: [for (final target in push.targets.values) row(target)],
      ),
    ],
  );
}
