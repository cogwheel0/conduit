import 'dart:io' show Platform;

import 'package:flutter/widgets.dart';

import '../../../core/services/haptic_service.dart';
import '../../../shared/theme/theme_extensions.dart';
import '../../../shared/widgets/conduit_components.dart';
import '../../../shared/widgets/platform_ui/vocabulary.dart';

/// Chevron / expand icon for section headers, which folder rows share.
IconData sidebarSectionDisclosureIcon(bool isExpanded) {
  if (Platform.isIOS) {
    return isExpanded
        ? CupertinoIcons.chevron_down
        : CupertinoIcons.chevron_right;
  }
  return isExpanded ? Icons.expand_more : Icons.chevron_right_rounded;
}

/// The arrow at the end of a folder's row, which opens and closes the folder
/// in place. A screen reader says the folder's [name] for it, as for the row,
/// and then whether the folder is open.
class FolderDisclosureButton extends StatelessWidget {
  const FolderDisclosureButton({
    super.key,
    required this.name,
    required this.isExpanded,
    required this.onToggle,
  });

  final String name;
  final bool isExpanded;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    // Material's pair reads "Expanded" for an open folder and "Collapsed"
    // for a closed one.
    final localizations = MaterialLocalizations.of(context);
    return MergeSemantics(
      child: Semantics(
        expanded: isExpanded,
        value: isExpanded
            ? localizations.collapsedHint
            : localizations.expandedHint,
        child: ConduitIconButton(
          icon: sidebarSectionDisclosureIcon(isExpanded),
          iconColor: context.conduitTheme.iconSecondary,
          tooltip: name,
          isCompact: true,
          onPressed: () {
            ConduitHaptics.selectionClick();
            onToggle();
          },
        ),
      ),
    );
  }
}
