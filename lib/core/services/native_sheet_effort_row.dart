import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        OpenWebUiReasoningPickTarget,
        captureOpenWebUiReasoningPickTarget,
        reasoningEffortSentTo,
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
  NativeSheetEffortRow(
    this._ref,
    this._model,
    this._presentationId,
    this._update,
  ) : _target = captureOpenWebUiReasoningPickTarget(_ref);

  final Ref _ref;
  final Model _model;
  final String _presentationId;
  final NativeSheetEffortUpdate _update;
  final OpenWebUiReasoningPickTarget _target;

  /// The latest pick while it is being saved: the sheet shows it already.
  ({String effort, Future<void> saved})? _underWay;

  /// Shows the pick under way, or else what goes out. Again when that changed
  /// meanwhile: a tap on the sheet can cross an update sent to it.
  Future<void> show() async {
    for (String? shown; ;) {
      final sent = await reasoningEffortSentTo(_ref, _model, _target);
      final value = _underWay?.effort ?? sent;
      if (value == null || value == shown) return;
      shown = value;
      final policy = reasoningEffortPolicyForModel(_ref.read, _model);
      await _update(
        presentationId: _presentationId,
        value: _asSheetValue(value),
        options: policy.options,
        allowsCustom: policy.allowsCustom,
        onReasoningEffortChanged: policy.visible ? pick : null,
      );
    }
  }

  Future<void> pick(String effort) async {
    final mine = (
      effort: effort,
      saved: selectReasoningEffortForModel(
        _ref,
        _model,
        effort,
        target: _target,
      ),
    );
    _underWay = mine;
    var isShown = false;
    try {
      await mine.saved;
      isShown = _underWay == mine;
    } finally {
      if (_underWay == mine) _underWay = null;
      if (!isShown && _underWay == null) await show();
    }
  }
}

/// The sheet drops an update whose value doesn't have a pick's form, options
/// and all. A chat can hold another one, saved elsewhere ("very high").
String _asSheetValue(String effort) {
  final value = effort
      .replaceAll(RegExp('[^a-z0-9_-]+'), '-')
      .replaceFirst(RegExp('^[_-]+'), '');
  if (value.isEmpty) return kAutomaticReasoningEffort;
  return value.length > 64 ? value.substring(0, 64) : value;
}
