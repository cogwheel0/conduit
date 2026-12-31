import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit_core/features/workspace/providers/workspace_switches.dart';

/// The switch of an item whose editor is open. It shows each press at once; the rest of
/// the editor waits for the answer. What handles a press is not awaited: Settings hands
/// over the next one once that is done.
final class WorkspaceEditorSwitch {
  bool? _on;
  bool _asked = false;

  bool get isTurning => _on != null;

  /// The side to show for an item the editor has on [said].
  bool shown(bool said) => _on ?? said;

  void begin(bool on) {
    _on = on;
    _asked = false;
  }

  /// Presses it once more, where it is on its way: this is the press that counts then,
  /// and [draw]s it.
  bool pressedAgain<T>(
    WorkspaceSwitching<T> items,
    String id,
    Future<void> Function() draw,
  ) {
    final on = _on;
    if (on == null) return false;
    _on = !on;
    if (_asked) items.setActive(id, !on).ignore();
    unawaited(draw());
    return true;
  }

  /// Asks for what [begin] began. [taken] is handed the item as the server has it; that
  /// it is not on the side pressed last is a failure.
  Future<void> ask<T>(
    WorkspaceSwitching<T> items,
    String id,
    void Function(T item) taken,
  ) async {
    _asked = true;
    try {
      final item = (await items.setActive(id, _on!)).item;
      if (item != null) taken(item);
      if (item == null || items.itsSwitch.isOn(item) != _on) {
        throw StateError('The item is not on the side pressed last.');
      }
    } finally {
      _on = null;
    }
  }

  NativeSheetItemConfig row(
    String id, {
    required bool said,
    required String activate,
    required String deactivate,
    required bool busy,
  }) {
    final on = shown(said);
    return NativeSheetItemConfig(
      id: id,
      title: on ? deactivate : activate,
      sfSymbol: on ? 'pause.circle' : 'play.circle',
      showsDisclosure: false,
      disabled: busy && !isTurning,
    );
  }
}
