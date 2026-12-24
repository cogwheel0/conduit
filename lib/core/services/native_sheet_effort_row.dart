import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        OpenWebUiReasoningPickTarget,
        captureOpenWebUiReasoningPickTarget,
        selectReasoningEffortForModel;
import 'package:conduit_core/features/chat/providers/reasoning_effort_provider.dart';
import 'package:conduit_core/models/model.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// `NativeSheetBridge.updateModelSelectorReasoningEffort`.
typedef NativeSheetEffortUpdate = Future<void> Function({
  required String presentationId,
  required String value,
  required List<String> options,
  required bool allowsCustom,
  Future<void> Function(String value)? onReasoningEffortChanged,
});

/// The effort row of one native model selector. The chat and account its picks
/// are for are fixed as the sheet opens: it outlives a chat or account switch.
final class NativeSheetEffortRow {
  NativeSheetEffortRow(this._ref, this._presentationId, this._update)
    : _target = captureOpenWebUiReasoningPickTarget(_ref);

  final Ref _ref;
  final String _presentationId;
  final NativeSheetEffortUpdate _update;
  final OpenWebUiReasoningPickTarget _target;

  /// The effort that goes out, with [pick] the one of [model]'s own.
  String shown(Model model, {String? pick}) => reasoningEffortInOpenChat(
    _ref.read,
    model,
    pick: pick ?? reasoningEffortForModel(_ref.read, model),
  );

  Future<void> pick(Model model, String effort) async {
    try {
      await selectReasoningEffortForModel(_ref, model, effort, target: _target);
    } catch (_) {
      // The row already shows the pick: it goes back to what goes out.
      final policy = reasoningEffortPolicyForModel(_ref.read, model);
      await _update(
        presentationId: _presentationId,
        value: shown(model),
        options: policy.options,
        allowsCustom: policy.allowsCustom,
        onReasoningEffortChanged: (value) => pick(model, value),
      );
      rethrow;
    }
  }
}
