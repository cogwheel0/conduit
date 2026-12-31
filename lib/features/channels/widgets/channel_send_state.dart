import 'dart:async';

import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/utils/debug_logger.dart';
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
