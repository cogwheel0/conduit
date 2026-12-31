import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit_core/features/hermes/models/hermes_connection_profile.dart';
import 'package:conduit_core/features/hermes/providers/hermes_connection_switch_prompt.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/widgets/adaptive_selection_sheet.dart';
import '../../../shared/widgets/adaptive_toolbar_components.dart';

/// Up to two initials for a Hermes connection name; "HA" (Hermes Agent)
/// without a usable name.
String hermesConnectionInitials(String? name) {
  final words = (name ?? '')
      .split(RegExp(r'[\s._-]+'))
      .where((word) => word.isNotEmpty)
      .toList(growable: false);
  if (words.isEmpty) return 'HA';
  final initials = words.length == 1
      ? words.single.characters.take(2).toString()
      : '${words[0].characters.first}${words[1].characters.first}';
  return initials.toUpperCase();
}

/// "Desktop Gateway · host" style summary of a saved connection.
String hermesConnectionSummary(
  HermesConnectionProfile profile,
  AppLocalizations l10n,
) {
  final parts = hermesConnectionSummaryParts(profile);
  return [
    parts.desktopGateway
        ? l10n.hermesDesktopGateway
        : l10n.hermesModeResponsesApi,
    if (parts.host.isNotEmpty) parts.host,
    // Its credentials travel in the clear, consented to or not.
    if (parts.plainHttp) l10n.hermesNotEncrypted,
  ].join(' · ');
}

/// The app's [HermesConnectionSwitchPrompt]: asks, through the UI request
/// port, whether to switch to [connectionName] to continue a chat's session,
/// or with [removed] whether to go on there without the chat's own connection.
Future<bool> confirmHermesConnectionSwitch(
  UiRequestPort requests,
  String connectionName, {
  required bool removed,
  required bool withoutHistory,
}) async {
  final context = NavigationService.context;
  final l10n = context == null ? null : AppLocalizations.of(context);
  if (l10n == null) return false;
  if (removed) {
    return requests.confirm(
      title: l10n.hermesConnectionRemovedPromptTitle(connectionName),
      message: [
        l10n.hermesConnectionRemovedPromptMessage,
        withoutHistory
            ? l10n.hermesKeepCurrentWithoutHistory
            : l10n.hermesConnectionRemovedSendsHistory(connectionName),
      ].join('\n\n'),
      confirmLabel: l10n.continueAction,
      cancelLabel: l10n.cancel,
    );
  }
  return requests.confirm(
    title: l10n.hermesSwitchConnectionPromptTitle(connectionName),
    message: [
      l10n.hermesSwitchConnectionPromptMessage(connectionName),
      if (withoutHistory) l10n.hermesKeepCurrentWithoutHistory,
    ].join('\n\n'),
    confirmLabel: l10n.hermesSwitchConnectionConfirm,
    cancelLabel: l10n.hermesKeepCurrentConnection,
  );
}

/// The Hermes connection picked, until the switch to it has ended: Accounts, the
/// header and its picker mark or name it at once.
final hermesConnectionPressedProvider =
    NotifierProvider<HermesConnectionPressed, String?>(
      HermesConnectionPressed.new,
    );

final class HermesConnectionPressed extends Notifier<String?> {
  final _running = <String>[];
  int _presses = 0;

  @override
  String? build() => null;

  /// Whether a switch to another than [connectionId] is on its way.
  bool switchesAwayFrom(String connectionId) =>
      _running.any((id) => id != connectionId);

  /// Marks [connectionId] while [use] runs, or until another is pressed.
  Future<T> during<T>(String connectionId, Future<T> Function() use) async {
    final press = ++_presses;
    _running.add(connectionId);
    state = connectionId;
    try {
      return await use();
    } finally {
      _running.remove(connectionId);
      if (ref.mounted && _presses == press) state = null;
    }
  }
}

/// The connection to mark as the active one: the one picked last until the switch to
/// it has ended, then the one that is.
final hermesMarkedConnectionIdProvider = Provider<String?>(
  (ref) =>
      ref.watch(hermesConnectionPressedProvider) ??
      ref.watch(hermesActiveConnectionIdProvider),
);

/// [hermesMarkedConnectionIdProvider]'s name.
final hermesMarkedConnectionNameProvider = Provider<String?>((ref) {
  final picked = ref.watch(hermesConnectionPressedProvider);
  final active = ref.watch(hermesActiveConnectionNameProvider);
  if (picked == null) return active;
  final saved = ref.watch(hermesConnectionsProvider);
  return saved.where((c) => c.id == picked).firstOrNull?.name ?? active;
});

/// Makes [connectionId] the active Hermes connection, marked at once, reporting a
/// failure to the user. Returns whether the switch happened.
Future<bool> switchHermesConnection(
  BuildContext context,
  WidgetRef ref,
  String connectionId,
) => ref
    .read(hermesConnectionPressedProvider.notifier)
    .during(
      connectionId,
      () => switchHermesConnectionOf(
        context,
        ref.read(hermesConfigProvider.notifier),
        connectionId,
      ),
    );

/// [switchHermesConnection] through [config], for a caller with no widget
/// ref, such as a tapped notification.
Future<bool> switchHermesConnectionOf(
  BuildContext context,
  HermesConfigController config,
  String connectionId,
) async {
  final failureMessage = AppLocalizations.of(context)!
      .hermesSwitchConnectionFailed;
  try {
    await config.setActiveConnection(connectionId);
    return true;
  } catch (error) {
    DebugLogger.warning(
      'connection-switch-failed',
      scope: 'hermes/connections',
      data: {'errorType': error.runtimeType.toString()},
    );
    if (context.mounted) {
      AdaptiveSnackBar.show(
        context,
        message: failureMessage,
        type: AdaptiveSnackBarType.error,
      );
    }
    return false;
  }
}

/// Switches to [picked] in either picker. A connection can change or disappear while
/// a picker is open.
Future<void> _switchToPicked(
  BuildContext context,
  WidgetRef ref,
  String? picked,
) async {
  if (picked == null) return;
  final canSwitch = canSwitchHermesConnection(
    picked: picked,
    active: ref.read(hermesMarkedConnectionIdProvider),
    saved: ref.read(hermesConnectionsProvider).map((c) => c.id),
  );
  if (!canSwitch) return;
  await switchHermesConnection(context, ref, picked);
}

/// Lists the saved connections with the active one checked; picking another
/// switches to it.
Future<void> showHermesConnectionPicker(
  BuildContext context,
  WidgetRef ref,
) async {
  final connections = ref.read(hermesConnectionsProvider);
  final markedId = ref.read(hermesMarkedConnectionIdProvider);
  final l10n = AppLocalizations.of(context)!;
  final picked = await showAdaptiveSelectionSheet<String>(
    context: context,
    builder: (sheetContext) => AdaptiveSelectionSheet(
      title: l10n.hermesSwitchConnectionTitle,
      itemCount: connections.length,
      initialChildSize: 0.45,
      minChildSize: 0.3,
      maxChildSize: 0.75,
      itemBuilder: (context, index) {
        final connection = connections[index];
        return AdaptiveSelectionTile(
          key: ValueKey<String>('hermes-connection-option-${connection.id}'),
          title: connection.name,
          subtitle: hermesConnectionSummary(connection, l10n),
          selected: connection.id == markedId,
          onTap: () => Navigator.of(sheetContext).pop(connection.id),
        );
      },
    ),
  );
  if (context.mounted) await _switchToPicked(context, ref, picked);
}

/// Opens the saved connections as a native menu under [anchor], with the
/// active one checked and each one's [hermesConnectionSummary] under its
/// name; picking another switches to it. Without a native menu
/// (before iOS 26, or on Android) they open as [showHermesConnectionPicker]'s
/// sheet instead.
Future<void> showHermesConnectionMenu(
  BuildContext anchor,
  WidgetRef ref,
) async {
  if (!AdaptiveAnchoredMenu.canShow(anchor)) {
    return showHermesConnectionPicker(anchor, ref);
  }
  final connections = ref.read(hermesConnectionsProvider);
  final markedId = ref.read(hermesMarkedConnectionIdProvider);
  final l10n = AppLocalizations.of(anchor)!;
  final picked = await AdaptiveAnchoredMenu.show(
    anchorContext: anchor,
    items: [
      for (final connection in connections)
        AdaptiveAnchoredMenuItem(
          id: connection.id,
          label: connection.name,
          subtitle: hermesConnectionSummary(connection, l10n),
          checked: connection.id == markedId,
        ),
    ],
  );
  if (anchor.mounted) await _switchToPicked(anchor, ref, picked);
}

/// The Hermes sidebar header's centre: the active connection's name in the
/// glass pill the chat header uses for its model, opening
/// [showHermesConnectionMenu]. Shown only while more than one connection is
/// saved; with one there is nothing to switch to, and the header names
/// nothing.
class HermesConnectionHeaderSwitcher extends ConsumerWidget {
  const HermesConnectionHeaderSwitcher({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final name = ref.watch(hermesMarkedConnectionNameProvider);
    final count = ref.watch(hermesConnectionsProvider).length;
    if (name == null || count < 2) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    return LayoutBuilder(
      builder: (context, constraints) => Semantics(
        hint: l10n.hermesSwitchConnectionTitle,
        child: Builder(
          builder: (anchor) => ConduitAdaptiveAppBarModelSelector(
            key: const ValueKey<String>('hermes-connection-switcher'),
            label: name,
            maxWidth: math.min(
              constraints.maxWidth,
              kConduitAdaptiveToolbarMaxModelSelectorWidth,
            ),
            onPressed: () => showHermesConnectionMenu(anchor, ref),
          ),
        ),
      ),
    );
  }
}
