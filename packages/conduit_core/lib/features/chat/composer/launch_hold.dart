import 'package:riverpod/riverpod.dart';

/// This start's hold: ended by whatever the person or something outside the
/// app does first, a new chat among them.
final launchHoldProvider = Provider<LaunchHold>((ref) => LaunchHold());

/// The app's right, after a start, to open a chat or change the model by
/// itself, to go on with what the last run began. It lasts until the person
/// first acts, whatever they do, and does not come back.
final class LaunchHold {
  bool _lasts = true;
  bool get lasts => _lasts;

  /// Undoes a step still under way; called as the hold ends.
  void Function()? onEnd;

  void end() {
    if (!_lasts) return;
    _lasts = false;
    onEnd?.call();
  }
}
