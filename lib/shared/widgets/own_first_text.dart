import 'package:flutter/widgets.dart';

/// [text] whose first line is the app's own sentence and shown whole; what a
/// server said, after it, takes [maxLines] at most. A screen reader reads all
/// of it.
class OwnFirstText extends StatelessWidget {
  const OwnFirstText(this.text, {super.key, this.style, required this.maxLines});

  final String text;
  final TextStyle? style;
  final int maxLines;

  @override
  Widget build(BuildContext context) {
    final end = text.indexOf('\n');
    if (end < 0) return Text(text, style: style);
    return MergeSemantics(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(text.substring(0, end), style: style),
          Text(
            text.substring(end + 1),
            style: style,
            maxLines: maxLines,
            overflow: TextOverflow.ellipsis,
          ),
        ],
      ),
    );
  }
}
