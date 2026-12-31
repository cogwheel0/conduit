import 'dart:async';

import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/settings_pages.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit_core/features/workspace/providers/workspace_switches.dart';

/// Whether what was changed in an editor may go.
Future<bool> mayDiscardEdits(
  SettingsSurface surface,
  AppLocalizations l10n,
) async =>
    await surface.ask(
      title: l10n.workspaceEditorDiscardTitle,
      message: l10n.workspaceEditorDiscardMessage,
      actions: [
        NativeSheetAlertAction(
          'keep',
          l10n.workspaceEditorKeepEditing,
          style: NativeSheetAlertStyle.cancel,
        ),
        NativeSheetAlertAction(
          'discard',
          l10n.workspaceEditorDiscardConfirm,
          style: NativeSheetAlertStyle.destructive,
        ),
      ],
    ) ==
    'discard';

/// The switch of an item whose editor is open. It shows each press at once; the rest of
/// the editor waits for the answer. What handles a press is not awaited: Settings hands
/// over the next one once that is done.
final class WorkspaceEditorSwitch {
  /// The side pressed last, until its press is answered.
  bool? _on;

  /// The answer to the press asked for last.
  Future<({bool last, Object? item})>? _asked;

  bool get isTurning => _on != null;

  /// The side to show for an item the editor has on [said].
  bool shown(bool said) => _on ?? said;

  void begin(bool on) {
    _on = on;
    _asked = null;
  }

  /// Presses it once more, where it is on its way: this is the press that counts then,
  /// and [draw]s it. Where the editor is no longer the account's in use ([current]), it
  /// is nobody's: [items] are the next account's.
  bool pressedAgain<T>(
    WorkspaceSwitching<T> items,
    String id,
    bool current,
    Future<void> Function() draw,
  ) {
    final on = _on;
    if (on == null) return false;
    if (!current) return true;
    _on = !on;
    if (_asked != null) _asked = items.setActive(id, !on)..ignore();
    unawaited(draw());
    return true;
  }

  /// Asks for what [begin] began, and ends with the press that was the last by then. Only
  /// that one counts: that the item is not on its side is a failure. [taken] is handed
  /// the item as the server has it, also where the last press was refused.
  Future<void> ask<T>(
    WorkspaceSwitching<T> items,
    String id,
    void Function(T item) taken,
  ) async {
    final its = items.itsSwitch;
    try {
      _asked = items.setActive(id, _on!);
      while (true) {
        final (press, on) = (_asked!, _on!);
        T? item;
        (Object, StackTrace)? refused;
        try {
          item = (await press).item as T?;
        } catch (error, stackTrace) {
          refused = (error, stackTrace);
          item = its.confirmed(id);
        }
        if (!identical(press, _asked)) continue;
        if (item != null) taken(item);
        if (refused case (final error, final stackTrace)?) {
          Error.throwWithStackTrace(error, stackTrace);
        }
        if (item == null || its.isOn(item) != on) {
          throw StateError('The item is not on the side pressed last.');
        }
        return;
      }
    } finally {
      _on = null;
      _asked = null;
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
