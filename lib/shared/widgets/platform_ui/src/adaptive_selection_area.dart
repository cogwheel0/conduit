import 'package:material_ui/material_ui.dart';

import 'adaptive_text_selection_menu.dart';
import 'ios_text_magnifier.dart';

/// Read-only text under [child] the reader can select and copy, with the
/// platform's magnifier and edit menu, as an answer's text has.
class AdaptiveSelectionArea extends StatelessWidget {
  const AdaptiveSelectionArea({
    super.key,
    required this.child,
    this.selectsAll = true,
  });

  final Widget child;

  /// Whether Select All is offered. Not over a list that makes its rows as
  /// they are shown: it would select those there are, and no others.
  final bool selectsAll;

  @override
  Widget build(BuildContext context) {
    final area = SelectionArea(
      magnifierConfiguration: nativeIosTextMagnifierConfiguration,
      contextMenuBuilder: (context, state) =>
          AdaptiveTextSelectionMenu.selectableRegion(
            state,
            items: selectsAll
                ? null
                : [
                    for (final item in state.contextMenuButtonItems)
                      if (item.type != ContextMenuButtonType.selectAll) item,
                  ],
          ),
      child: child,
    );
    if (selectsAll) return area;
    return Actions(
      actions: {
        SelectAllTextIntent: DoNothingAction(),
        ExpandSelectionToDocumentBoundaryIntent: DoNothingAction(),
      },
      child: area,
    );
  }
}
