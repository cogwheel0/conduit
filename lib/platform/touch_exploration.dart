import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

const _channel = MethodChannel('app.cogwheel.conduit/platform_environment');

/// Whether somebody explores the screen by touch, with TalkBack: null until
/// Android has said so, and everywhere else.
final touchExploration = ValueNotifier<bool?>(null);

/// Asks Android, once as the app starts. It tells of each change itself.
Future<void> readTouchExploration() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    final now = await _channel.invokeMethod<bool>('touchExploration');
    // A change can have been told meanwhile.
    touchExploration.value ??= now;
  } catch (_) {
    // [readsByTouch] goes by what Flutter knows.
  }
}

/// Takes [call] where it tells of a change. The channel has one listener.
bool tellsTouchExploration(MethodCall call) {
  if (call.method != 'touchExplorationChanged') return false;
  touchExploration.value = call.arguments as bool?;
  return true;
}

/// Whether a screen reader reads the screen. On Android, Flutter's own answer is
/// yes for any app that looks at the window: a password manager, too.
bool readsByTouch(BuildContext context) =>
    touchExploration.value ?? MediaQuery.accessibleNavigationOf(context);
