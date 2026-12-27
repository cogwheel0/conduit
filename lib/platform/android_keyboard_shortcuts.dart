import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter/widgets.dart' show SingleActivator;

const _channel = MethodChannel('conduit/keyboard_shortcuts');

/// Gives Android the shortcuts its own list names (Meta-/).
Future<void> showAndroidKeyboardShortcuts(
  List<(String, SingleActivator)> shortcuts,
) async {
  try {
    await _channel.invokeMethod<void>('show', [
      for (final (title, keys) in shortcuts)
        {
          'title': title,
          'key': keys.trigger.keyLabel.toLowerCase(),
          'control': keys.control,
          'shift': keys.shift,
        },
    ]);
  } catch (error) {
    DebugLogger.error(
      'keyboard-shortcuts-failed',
      scope: 'platform/keyboard',
      error: error,
    );
  }
}
