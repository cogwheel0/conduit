import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What a message box does for the app's keyboard shortcuts.
typedef ComposerKeys = ({
  bool Function() onScreen,
  VoidCallback focus,
  VoidCallback dictate,
  VoidCallback call,
});

/// A box's place among them: it says when it has the cursor, and goes.
typedef ComposerKeysPlace = ({VoidCallback used, VoidCallback leave});

/// The message boxes there are: one page can cover another's, and a channel
/// shows its thread's beside its own.
class ComposerKeysRegistry {
  /// In the order they were opened, those that had the cursor after the rest,
  /// the last to have it at the end.
  final List<ComposerKeys> _boxes = [];
  int _used = 0;

  ComposerKeysPlace add(ComposerKeys box) {
    _boxes.insert(_boxes.length - _used, box);
    void leave() {
      final at = _boxes.indexOf(box);
      if (at < 0) return;
      if (at >= _boxes.length - _used) _used--;
      _boxes.removeAt(at);
    }

    return (
      used: () {
        if (!_boxes.contains(box)) return;
        leave();
        _boxes.add(box);
        _used++;
      },
      leave: leave,
    );
  }

  /// The box on screen that has or last had the cursor, else the one opened
  /// last, if there is one.
  ComposerKeys? get shown =>
      _boxes.reversed.where((box) => box.onScreen()).firstOrNull;
}

final composerKeysProvider = Provider<ComposerKeysRegistry>(
  (ref) => ComposerKeysRegistry(),
);
