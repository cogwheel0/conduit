part of 'conduit_components.dart';

/// Whether the text is so large that a button's words may take more than one line.
bool _buttonWraps(BuildContext context) =>
    MediaQuery.textScalerOf(context).scale(1) > 1.3;

/// The room [button] needs for its words in [maxWidth]: its usual height as long as
/// they fit in it, and more once they don't. Its corners are those of one line.
({double height, double radius, EdgeInsets padding, bool severalLines})
_measureButton(
  BuildContext context,
  ConduitButton button, {
  required double maxWidth,
}) {
  final usual = button.isCompact
      ? TouchTarget.minimum
      : TouchTarget.comfortable;
  final line = _buttonWords(context, button).height;
  final wraps = button.icon == null || _buttonWraps(context);
  final words = maxWidth.isFinite && wraps
      ? _buttonWords(
          context,
          button,
          maxWidth: maxWidth - _besideButtonWords(button),
        ).height
      : line;
  double around(double words) => math.max(usual, words + Spacing.xs * 2);
  final height = around(words);
  return (
    height: height,
    radius: around(line) / 2,
    severalLines: words > line,
    padding: EdgeInsets.symmetric(
      horizontal: _buttonPadding(button),
      vertical: math.min(Spacing.sm, (height - words) / 2),
    ),
  );
}

double _buttonPadding(ConduitButton button) =>
    button.isCompact ? Spacing.md : Spacing.buttonPadding;

double _besideButtonWords(ConduitButton button) =>
    _buttonPadding(button) * 2 +
    (button.icon == null ? 0 : IconSize.small + Spacing.iconSpacing);

/// The size of [button]'s words, as its platform draws them.
Size _buttonWords(
  BuildContext context,
  ConduitButton button, {
  double maxWidth = double.infinity,
}) {
  final platform = PlatformUiCapabilities.isIOS
      ? CupertinoTheme.of(context).textTheme.textStyle
      : Theme.of(context).textTheme.labelLarge ?? const TextStyle();
  final painter = TextPainter(
    text: TextSpan(
      text: button._shownText,
      style: platform
          .merge(AppTypography.standard)
          .copyWith(
            fontWeight: MediaQuery.boldTextOf(context)
                ? FontWeight.bold
                : FontWeight.w600,
          ),
    ),
    textDirection: Directionality.of(context),
    textScaler: MediaQuery.textScalerOf(context),
  )..layout(maxWidth: math.max(0, maxWidth));
  final size = painter.size;
  painter.dispose();
  return size;
}

/// The width [button]'s words need on one line.
double _buttonWidth(BuildContext context, ConduitButton button) =>
    _buttonWords(context, button).width + _besideButtonWords(button);

/// Whether [button], left to take its own width, stays within [maxWidth].
bool _buttonFits(BuildContext context, ConduitButton button, double maxWidth) =>
    math.max(
      _buttonWidth(context, button),
      button._contentMinWidth(
        context,
        AppTypography.standard.copyWith(fontWeight: FontWeight.w600),
      ),
    ) <=
    maxWidth;

/// Buttons beside each other, or one under the other where large text or long
/// words leave them no room for that.
class ConduitButtonRow extends StatelessWidget {
  /// Each as wide as its words, at the row's end, or its start.
  const ConduitButtonRow({
    super.key,
    required this.children,
    this.spacing = Spacing.sm,
    this.atStart = false,
  }) : _equal = null;

  /// Each as wide as the others, over the whole row.
  const ConduitButtonRow.equal({
    super.key,
    required List<ConduitButton> this.children,
    this.spacing = Spacing.sm,
  }) : _equal = children,
       atStart = true;

  final List<Widget> children;
  final double spacing;
  final bool atStart;
  final List<ConduitButton>? _equal;

  @override
  Widget build(BuildContext context) {
    final equal = _equal;
    if (equal == null) {
      return LayoutBuilder(
        builder: (context, constraints) => OverflowBar(
          alignment: atStart ? MainAxisAlignment.start : MainAxisAlignment.end,
          overflowAlignment: atStart
              ? OverflowBarAlignment.start
              : OverflowBarAlignment.end,
          spacing: spacing,
          overflowSpacing: Spacing.sm,
          children: [
            for (final child in children)
              // A platform's button may fill the width it is offered.
              child is ConduitButton &&
                      _buttonFits(context, child, constraints.maxWidth)
                  ? UnconstrainedBox(
                      constrainedAxis: Axis.vertical,
                      child: child,
                    )
                  : child,
          ],
        ),
      );
    }
    return LayoutBuilder(
      builder: (context, constraints) {
        final each =
            (constraints.maxWidth - spacing * (equal.length - 1)) /
            equal.length;
        final beside = equal.every(
          (button) => _buttonWidth(context, button) <= each,
        );
        return Flex(
          direction: beside ? Axis.horizontal : Axis.vertical,
          mainAxisSize: beside ? MainAxisSize.max : MainAxisSize.min,
          crossAxisAlignment: beside
              ? CrossAxisAlignment.center
              : CrossAxisAlignment.stretch,
          spacing: beside ? spacing : Spacing.sm,
          children: [
            for (final button in equal)
              beside ? Expanded(child: button) : button,
          ],
        );
      },
    );
  }
}
