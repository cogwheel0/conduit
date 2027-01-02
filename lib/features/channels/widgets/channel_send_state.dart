import 'dart:async';

import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit_core/features/channels/providers/channel_sends.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../utils/channel_request_owner.dart';

/// Waits for what comes of [sent]. The message itself shows that it wasn't
/// sent; [say] adds why, where that is known and [shown] still holds.
Future<void> followChannelSend(
  WidgetRef ref,
  Future<void> sent, {
  required bool Function() shown,
  required void Function(Object error) say,
}) async {
  final api = ref.read(apiServiceProvider);
  final session = ref.read(openWebUiAuthSessionEpochProvider);
  try {
    await sent;
  } catch (error, stackTrace) {
    DebugLogger.error(
      'send-failed',
      scope: 'channels/send',
      stackTrace: stackTrace,
      data: {'errorType': error.runtimeType.toString()},
    );
    if (shown() &&
        api != null &&
        isChannelRequestOwnerCurrent(
          ref: ref,
          api: api,
          authSessionEpoch: session,
        )) {
      say(error);
    }
  }
}

/// Lets go of [send], which wasn't sent, and offers Undo.
Future<void> dropChannelSend(
  BuildContext context,
  WidgetRef ref,
  ChannelSend send,
) async {
  final l10n = AppLocalizations.of(context)!;
  final report = Navigator.of(context, rootNavigator: true).context;
  final sends = ref.read(channelSendsProvider.notifier);
  if (!await sends.drop(send.id) || !report.mounted) return;
  AdaptiveSnackBar.show(
    // Over a thread's sheet, which is on a navigator of its own, while it is
    // there.
    context.mounted ? context : report,
    message: l10n.channelMessageDeleted,
    action: l10n.queuedDraftUndo,
    onActionPressed: () => unawaited(sends.restore(send.id)),
  );
}
