import 'package:material_ui/material_ui.dart';

import 'adaptive_text_selection_menu.dart';
import 'ios_text_magnifier.dart';

/// Read-only text under [child] the reader can select and copy, with the
/// platform's magnifier and edit menu, as an answer's text has.
class AdaptiveSelectionArea extends StatelessWidget {
  const AdaptiveSelectionArea({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) => SelectionArea(
    magnifierConfiguration: nativeIosTextMagnifierConfiguration,
    contextMenuBuilder: (context, state) =>
        AdaptiveTextSelectionMenu.selectableRegion(state),
    child: child,
  );
}
