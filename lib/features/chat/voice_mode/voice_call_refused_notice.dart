import 'dart:math' as math;

import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:flutter/widgets.dart';

import '../../../l10n/app_localizations.dart';
import '../../../shared/theme/theme_extensions.dart';

/// What a call was refused, with the way to turn it on again: side by side
/// where the sentence fits in two lines beside the button, else the button
/// below it. Neither is cut.
class VoiceCallRefusedNotice extends StatelessWidget {
  const VoiceCallRefusedNotice({
    super.key,
    required this.message,
    required this.style,
    required this.onOpenSettings,
    required this.onGlass,
  });

  final String message;

  /// The theme's whole style for both texts, so that what is measured is what
  /// is drawn whatever the button or the glass hands down.
  final TextStyle style;
  final VoidCallback onOpenSettings;

  /// Whether it shows in the iOS 26 island, which keeps [heightFor] free in
  /// every call.
  final bool onGlass;

  static const double _gap = Spacing.sm;
  static const double _buttonPadding = Spacing.xs;

  static TextStyle _label(TextStyle style) =>
      style.copyWith(fontWeight: FontWeight.w600);

  static double _buttonHeight(bool onGlass) =>
      onGlass ? TouchTarget.micro : TouchTarget.medium;

  /// The height [message] takes in the island at [width].
  static double heightFor(
    BuildContext context,
    String message,
    TextStyle style,
    double width,
  ) => _measure(context, message, style, width, onGlass: true).height;

  static ({bool stacked, double height}) _measure(
    BuildContext context,
    String message,
    TextStyle style,
    double width, {
    required bool onGlass,
  }) {
    TextPainter layOut(TextStyle style, String text, double maxWidth) =>
        TextPainter(
          // As `Text` draws it under Bold Text.
          text: TextSpan(
            text: text,
            style: MediaQuery.boldTextOf(context)
                ? style.copyWith(fontWeight: FontWeight.bold)
                : style,
          ),
          textDirection: Directionality.of(context),
          textScaler: MediaQuery.textScalerOf(context),
        )..layout(maxWidth: math.max(0, maxWidth));

    final label = layOut(
      _label(style),
      AppLocalizations.of(context)!.openSettings,
      width - 2 * _buttonPadding,
    );
    final button = math.max(label.height, _buttonHeight(onGlass));
    final besideWidth =
        width -
        _gap -
        math.max(label.width.ceilToDouble() + 2 * _buttonPadding, button);
    final beside = layOut(style, message, besideWidth);
    final stacked =
        beside.minIntrinsicWidth > besideWidth ||
        beside.computeLineMetrics().length > 2;
    final below = layOut(style, message, width);
    final height = stacked
        ? below.height + button
        : math.max(beside.height, button);
    for (final painter in [label, beside, below]) {
      painter.dispose();
    }
    return (stacked: stacked, height: height);
  }

  @override
  Widget build(BuildContext context) {
    final sentence = Text(
      message,
      style: style.copyWith(color: context.conduitTheme.error),
    );
    final button = AdaptiveButton.child(
      onPressed: onOpenSettings,
      style: AdaptiveButtonStyle.plain,
      size: AdaptiveButtonSize.small,
      minSize: Size.square(_buttonHeight(onGlass)),
      padding: const EdgeInsets.symmetric(horizontal: _buttonPadding),
      child: Text(
        AppLocalizations.of(context)!.openSettings,
        style: _label(style)
            .copyWith(color: context.conduitTheme.buttonPrimary),
      ),
    );
    return LayoutBuilder(
      builder: (context, constraints) =>
          _measure(
            context,
            message,
            style,
            constraints.maxWidth,
            onGlass: onGlass,
          ).stacked
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                sentence,
                Align(
                  alignment: AlignmentDirectional.centerEnd,
                  heightFactor: 1,
                  child: button,
                ),
              ],
            )
          : Row(
              children: [
                Expanded(child: sentence),
                const SizedBox(width: _gap),
                button,
              ],
            ),
    );
  }
}
