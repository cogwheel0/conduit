import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart';

import 'conduit_platform_apis.g.dart';

/// A screen drawn natively over the Flutter view.
enum NativeScreen {
  /// Debug builds only: proves the way in and out.
  placeholder(PlatformNativeScreen.placeholder);

  const NativeScreen(this._platform);

  final PlatformNativeScreen _platform;
}

/// How a native screen ended.
sealed class NativeScreenOutcome {
  const NativeScreenOutcome();
}

/// It was not shown: this build or platform has none, or another native
/// screen is up (one at a time; the two are not told apart).
final class NativeScreenUnavailable extends NativeScreenOutcome {
  const NativeScreenUnavailable();
}

/// The person went back to the screen that opened it.
final class NativeScreenClosed extends NativeScreenOutcome {
  const NativeScreenClosed();
}

/// The person picked chat [chatId], an id as the protocol's `chats.list`
/// gives it.
final class NativeScreenOpensChat extends NativeScreenOutcome {
  const NativeScreenOpensChat(this.chatId);

  final String chatId;
}

/// Opens native screens over Flutter (`NativeScreenHostApi`). Flutter stays
/// underneath, as it was, and acts on what the screen hands back once the
/// screen is gone.
class NativeScreens {
  NativeScreens({NativeScreenHostApi? api})
    : _api = api ?? NativeScreenHostApi();

  static final NativeScreens instance = NativeScreens();

  final NativeScreenHostApi _api;

  /// Shows [screen] and completes once it has gone, saying how.
  ///
  /// A chat the screen picks is looked up by [resolveChat] once the screen
  /// has gone (the core's `handedBackChat`), and opens through [openChat];
  /// one that cannot open here goes to [cannotOpen].
  Future<NativeScreenOutcome> present(
    NativeScreen screen, {
    required Conversation? Function(String chatId) resolveChat,
    required Future<void> Function(Conversation chat) openChat,
    required void Function() cannotOpen,
  }) async {
    final outcome = await _show(screen);
    if (outcome case NativeScreenOpensChat(:final chatId)) {
      if (resolveChat(chatId) case final chat?) {
        await openChat(chat);
      } else {
        cannotOpen();
      }
    }
    return outcome;
  }

  Future<NativeScreenOutcome> _show(NativeScreen screen) async {
    final PlatformNativeScreenResult result;
    try {
      result = await _api.present(
        PlatformNativeScreenRequest(screen: screen._platform),
      );
    } on PlatformException catch (error, stackTrace) {
      // No handler on the platform side, or it failed: Flutter stays.
      DebugLogger.error(
        'present-failed',
        scope: 'platform/native-screens',
        error: error,
        stackTrace: stackTrace,
        data: {'screen': screen.name},
      );
      return const NativeScreenUnavailable();
    }
    return switch (result.exit) {
      PlatformNativeScreenExit.unavailable => const NativeScreenUnavailable(),
      PlatformNativeScreenExit.closed => const NativeScreenClosed(),
      PlatformNativeScreenExit.openChat => switch (result.chatId) {
        final chatId? when chatId.isNotEmpty => NativeScreenOpensChat(chatId),
        _ => const NativeScreenClosed(),
      },
    };
  }
}
