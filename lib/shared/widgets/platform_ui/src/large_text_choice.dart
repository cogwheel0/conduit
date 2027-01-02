import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:material_ui/material_ui.dart';

import 'adaptive_controls.dart';
import 'platform_ui_capabilities.dart';

/// What the chosen one of iOS's sliding segments draws its words with.
TextStyle cupertinoSegmentStyle(BuildContext context) =>
    DefaultTextStyle.of(context).style
        .merge(const TextStyle(fontSize: 13, fontWeight: FontWeight.w600));

/// [segments], or at large text sizes, where they can't hold their words on
/// one line, a row with the chosen words that opens a menu of them all.
class LargeTextChoice extends StatelessWidget {
  const LargeTextChoice({
    super.key,
    required this.labels,
    required this.selectedIndex,
    required this.style,
    required this.onSelected,
    required this.segments,
    this.enabled = true,
    this.canChoose,
    this.besideWords = 0,
    this.semanticLabel,
    this.unchosenLabel,
  });

  final List<String> labels;
  final int selectedIndex;

  /// What the segments draw their words with.
  final TextStyle style;

  /// Called after the menu's own haptic.
  final ValueChanged<int> onSelected;
  final Widget segments;
  final bool enabled;

  /// Whether one of [labels] can be chosen; each can without it.
  final bool Function(int index)? canChoose;

  /// What a segment holds beside its words, such as an icon.
  final double besideWords;

  /// What is chosen here, read before the chosen words.
  final String? semanticLabel;

  /// What the row says while none of [labels] is chosen.
  final String? unchosenLabel;

  @override
  Widget build(BuildContext context) {
    if (MediaQuery.textScalerOf(context).scale(1) <= 1.3) return segments;
    return LayoutBuilder(
      builder: (_, constraints) => _segmentsHold(context, constraints.maxWidth)
          ? segments
          : _menuRow(context),
    );
  }

  /// Whether each segment of a control [width] wide holds its words on one line.
  bool _segmentsHold(BuildContext context, double width) {
    if (!width.isFinite) return true;
    // The control's edge, the line before the next segment, and the room beside
    // the words.
    final room = (width - 6) / labels.length - 1 - 2 * 12 - besideWords;
    return labels.every((label) {
      final painter = TextPainter(
        text: TextSpan(
          text: label,
          style: MediaQuery.boldTextOf(context)
              ? style.copyWith(fontWeight: FontWeight.bold)
              : style,
        ),
        textDirection: Directionality.of(context),
        textScaler: MediaQuery.textScalerOf(context),
      )..layout();
      final holds = painter.width <= room;
      painter.dispose();
      return holds;
    });
  }

  Widget _menuRow(BuildContext context) {
    final ios = PlatformUiCapabilities.isIOS;
    final colors = Theme.of(context).colorScheme;
    final radius = BorderRadius.circular(ios ? 9 : 12);
    final chosen = selectedIndex >= 0 && selectedIndex < labels.length
        ? labels[selectedIndex]
        : unchosenLabel ?? '';
    final ink =
        (ios ? CupertinoColors.label.resolveFrom(context) : colors.onSurface)
            .withValues(alpha: enabled ? 1 : 0.38);
    final row = DecoratedBox(
      decoration: BoxDecoration(
        color: ios
            ? CupertinoColors.tertiarySystemFill.resolveFrom(context)
            : null,
        border: ios ? null : Border.all(color: colors.outline),
        borderRadius: radius,
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 44),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Row(
            children: [
              Expanded(
                child: Text(chosen, style: style.copyWith(color: ink)),
              ),
              const SizedBox(width: 8),
              Icon(
                ios
                    ? CupertinoIcons.chevron_up_chevron_down
                    : Icons.expand_more,
                size: 20,
                color: ink,
              ),
            ],
          ),
        ),
      ),
    );
    return MergeSemantics(
      child: Semantics(
        button: true,
        enabled: enabled,
        label: semanticLabel ?? chosen,
        value: semanticLabel == null ? null : chosen,
        child: enabled
            ? AdaptivePopupMenuButton.widget<int>(
                focusShape: RoundedRectangleBorder(borderRadius: radius),
                items: [
                  for (final (index, label) in labels.indexed)
                    AdaptivePopupMenuItem<int>(
                      value: index,
                      label: label,
                      checked: index == selectedIndex,
                      enabled: canChoose?.call(index) ?? true,
                    ),
                ],
                onSelected: (index, _) {
                  // The page may have taken the choice away under its menu.
                  if (context.mounted) onSelected(index);
                },
                child: ExcludeSemantics(child: row),
              )
            : ExcludeSemantics(child: row),
      ),
    );
  }
}
