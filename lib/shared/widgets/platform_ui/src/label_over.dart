import 'package:material_ui/material_ui.dart';

import '../../../theme/theme_extensions.dart';
import 'platform_ui_capabilities.dart';

/// A text field with its [label], which is above it at a large text size.
///
/// Material draws the label of a decoration on one line, in the field and over its
/// edge, and cuts it at the end. Above the field it takes the lines it needs.
class LabelOver extends StatefulWidget {
  const LabelOver({
    super.key,
    required this.label,
    required this.builder,
    this.onIOS = true,
  });

  final String label;

  /// The field, with this label in its decoration, or with none.
  final Widget Function(String? label) builder;

  /// Whether the field shows its label on iOS, too: an `AdaptiveTextField` doesn't.
  final bool onIOS;

  @override
  State<LabelOver> createState() => _LabelOverState();
}

class _LabelOverState extends State<LabelOver> {
  /// The field keeps its keyboard as the text size changes.
  final _field = GlobalKey();

  @override
  Widget build(BuildContext context) {
    final large = MediaQuery.textScalerOf(context).scale(1) > 1.3;
    if (!large || PlatformUiCapabilities.isIOS && !widget.onIOS) {
      return KeyedSubtree(key: _field, child: widget.builder(widget.label));
    }
    final drawn = Padding(
      padding: const EdgeInsets.only(bottom: Spacing.xs),
      child: Text(
        widget.label,
        style: AppTypography.standard.copyWith(
          color: context.conduitTheme.textSecondary,
        ),
      ),
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        // The field is named by it, but where the system can't be told a field's name.
        PlatformUiCapabilities.namesTextFields
            ? ExcludeSemantics(child: drawn)
            : Semantics(container: true, child: drawn),
        Semantics(
          label: widget.label,
          textField: true,
          child: KeyedSubtree(key: _field, child: widget.builder(null)),
        ),
      ],
    );
  }
}
