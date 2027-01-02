import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// The lines of a text field, by which a hint is shown whole.
///
/// A hint is drawn on the field's own lines and cut at the end of the last. At
/// a large text size a field of one line takes as many as its hint needs. What
/// is typed stays one line of text that wraps, and Return still ends it.
class HintLines {
  factory HintLines(
    BuildContext context, {
    required String? hint,
    required int? maxLines,
    int? minLines,
    bool obscureText = false,
    TextInputType? keyboardType,
    List<TextInputFormatter>? inputFormatters,
  }) {
    final wraps =
        hint != null &&
        hint.isNotEmpty &&
        maxLines == 1 &&
        !obscureText &&
        MediaQuery.textScalerOf(context).scale(1) > 1.3;
    return wraps
        ? HintLines._(
            wraps: true,
            // The longest hint, Stop's in Chat Settings, takes five.
            maxLines: 6,
            minLines: 1,
            keyboardType: keyboardType ?? TextInputType.text,
            inputFormatters: [
              ...?inputFormatters,
              FilteringTextInputFormatter.singleLineFormatter,
            ],
          )
        : HintLines._(
            wraps: false,
            maxLines: maxLines,
            minLines: minLines,
            keyboardType: keyboardType,
            inputFormatters: inputFormatters,
          );
  }

  const HintLines._({
    required this.wraps,
    required this.maxLines,
    required this.minLines,
    required this.keyboardType,
    required this.inputFormatters,
  });

  final bool wraps;
  final int? maxLines;
  final int? minLines;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;

  /// `InputDecoration.maintainHintSize`: once something is typed, the field is
  /// as high as that.
  bool? get maintainHintSize => wraps ? false : null;

  /// For `CupertinoTextField`: centred, a hint of more lines than the text runs
  /// out below.
  TextAlignVertical? get textAlignVertical =>
      maxLines == 1 ? null : TextAlignVertical.top;
}
