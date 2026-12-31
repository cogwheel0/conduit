import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/channels/providers/channel_providers.dart';
import 'package:conduit_core/models/channel.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/host_ports.dart';
import 'package:conduit_core/utils/debug_logger.dart';

import 'channel_presentation.dart';

/// Leaves [channel], or deletes it for everybody. It is gone at once, and
/// [close] closes what shows it. A server that refuses is told of over whatever
/// shows by then: the channel's page is gone, its row is back.
Future<void> partWithChannel(
  BuildContext context,
  Channel channel, {
  required VoidCallback close,
  bool delete = false,
}) async {
  final container = ProviderScope.containerOf(context, listen: false);
  final l10n = AppLocalizations.of(context)!;
  final session = container.read(openWebUiAuthSessionEpochProvider);
  bool isTheirs() =>
      identical(container.read(openWebUiAuthSessionEpochProvider), session);
  final list = container.read(channelsListProvider.notifier);
  final parted = delete ? list.delete(channel.id) : list.leave(channel.id);
  close();
  try {
    await parted;
  } catch (error, stackTrace) {
    DebugLogger.error(
      delete ? 'delete-channel-failed' : 'leave-channel-failed',
      scope: 'channels',
      stackTrace: stackTrace,
      data: {'errorType': error.runtimeType.toString()},
    );
    if (!isTheirs()) return;
    final name = channelDisplayName(
      channel,
      fallback: l10n.channelUnknownMember,
    );
    container
        .read(uiRequestPortProvider)
        .notify(
          UiNoticeLevel.error,
          delete
              ? l10n.channelDeleteRefused(name)
              : l10n.channelLeaveRefused(name),
          whileMeant: isTheirs,
        );
  }
}
