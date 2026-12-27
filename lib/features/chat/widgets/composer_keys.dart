import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What a message box does for the app's keyboard shortcuts.
typedef ComposerKeys = ({
  bool Function() onScreen,
  VoidCallback focus,
  VoidCallback dictate,
  VoidCallback call,
});

/// The message boxes there are: one page can cover another's.
class ComposerKeysRegistry {
  final List<ComposerKeys> _boxes = [];

  /// Adds [box]; the answer takes it away.
  VoidCallback add(ComposerKeys box) {
    _boxes.add(box);
    return () => _boxes.remove(box);
  }

  /// The box a person sees, if there is one.
  ComposerKeys? get shown =>
      _boxes.reversed.where((box) => box.onScreen()).firstOrNull;
}

final composerKeysProvider = Provider<ComposerKeysRegistry>(
  (ref) => ComposerKeysRegistry(),
);
