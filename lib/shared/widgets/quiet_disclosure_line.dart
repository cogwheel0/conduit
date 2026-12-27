import 'package:flutter/widgets.dart';

import '../theme/theme_extensions.dart';
import 'assistant_detail_header.dart';

/// A quiet line in the transcript that opens to [body]; without one it is
/// only the line.
class QuietDisclosureLine extends StatefulWidget {
  const QuietDisclosureLine({
    super.key,
    required this.title,
    this.showShimmer = false,
    this.body,
  });

  final String title;

  /// What the line tells of is still under way.
  final bool showShimmer;

  /// What it opens to, under the line.
  final List<Widget> Function(BuildContext context)? body;

  @override
  State<QuietDisclosureLine> createState() => _QuietDisclosureLineState();
}

class _QuietDisclosureLineState extends State<QuietDisclosureLine> {
  bool _open = false;

  void _toggle() => setState(() => _open = !_open);

  @override
  Widget build(BuildContext context) {
    final opens = widget.body != null;
    return Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Semantics(
            button: opens,
            expanded: opens ? _open : null,
            // Reached and opened from a keyboard or a switch too.
            child: FocusableActionDetector(
              enabled: opens,
              mouseCursor: opens ? SystemMouseCursors.click : MouseCursor.defer,
              actions: <Type, Action<Intent>>{
                ActivateIntent: CallbackAction<ActivateIntent>(
                  onInvoke: (_) {
                    _toggle();
                    return null;
                  },
                ),
              },
              child: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: opens ? _toggle : null,
                child: AssistantDetailHeader(
                  title: widget.title,
                  showShimmer: widget.showShimmer,
                  showChevron: opens,
                  useInlineChevron: true,
                  isExpanded: _open,
                ),
              ),
            ),
          ),
          if (_open) ...?widget.body?.call(context),
        ],
      ),
    );
  }
}
