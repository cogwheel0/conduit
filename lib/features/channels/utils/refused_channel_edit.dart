import 'dart:async';

import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/features/channels/utils/channel_refusal.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/connectivity_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/services/navigation_service.dart';
import '../../../shared/widgets/platform_ui/platform_ui.dart';
import '../widgets/channel_form_dialog.dart';

/// An edit of a channel that the server refused, as its notice says. The form opens
/// again with what was filled in, over whatever is shown by then: the page or the list
/// it was asked for on can be gone. It is the same session's alone.
final class RefusedChannelEdit {
  RefusedChannelEdit(
    BuildContext context,
    this._channel, {
    required this.includePrivacyToggle,
  }) : _container = ProviderScope.containerOf(context, listen: false) {
    _session = _container.read(openWebUiAuthSessionEpochProvider);
  }

  final Channel _channel;
  final bool includePrivacyToggle;
  final ProviderContainer _container;
  late final Object _session;

  bool get _isTheirs =>
      identical(_container.read(openWebUiAuthSessionEpochProvider), _session);

  /// Whether the list had it once. An admin can open one that their list never has.
  bool _wasListed = false;

  /// As it is now: it may have been edited since. Null once it is gone from the list; the
  /// open channel stays when it is deleted elsewhere.
  Channel? get _known {
    Channel? among(Iterable<Channel> channels) =>
        channels.where((channel) => channel.id == _channel.id).firstOrNull;
    final row = among(_container.read(channelsListProvider).value ?? const []);
    if (row == null && _wasListed) return null;
    _wasListed = row != null;
    return among([?_container.read(activeChannelProvider)]) ?? row ?? _channel;
  }

  void say(BuildContext context, Object error) {
    final l10n = AppLocalizations.of(context)!;
    final online = _container.read(isOnlineProvider);
    AdaptiveSnackBar.show(
      context,
      message: channelUnreachable(error, online: online)
          ? l10n.unableToConnectServer
          : l10n.namedActionFailed(l10n.channelEdit),
      type: AdaptiveSnackBarType.error,
      action: l10n.channelEdit,
      onActionPressed: () => unawaited(_openAgain()),
      whileMeant: () => _isTheirs && _known != null,
    );
  }

  Future<void> _openAgain() async {
    final context = NavigationService.context;
    final channel = _known;
    if (context == null || !context.mounted || channel == null) return;
    final result = await showEditChannelFormDialog(
      context,
      channel: channel,
      includePrivacyToggle: includePrivacyToggle,
    );
    if (result == null || !_isTheirs) return;
    try {
      await _container
          .read(channelsListProvider.notifier)
          .edit(
            channel,
            name: result.name,
            description: result.description,
            isPrivate: result.isPrivate,
          );
    } catch (error, stackTrace) {
      // The error itself can hold the server's address.
      DebugLogger.error(
        'edit-channel-failed',
        scope: 'channels/edit-again',
        stackTrace: stackTrace,
        data: {'errorType': error.runtimeType.toString()},
      );
      final shown = NavigationService.context;
      if (shown != null && shown.mounted && _isTheirs) say(shown, error);
    }
  }
}
