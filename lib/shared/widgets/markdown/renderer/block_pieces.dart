import 'package:flutter/widgets.dart';

import '../../../theme/theme_extensions.dart';

/// A quote's text with its bar, on the side where its lines begin.
class QuoteBar extends StatelessWidget {
  const QuoteBar({super.key, required this.color, required this.child});

  final Color color;
  final Widget child;

  @override
  Widget build(BuildContext context) => CustomPaint(
    painter: QuoteBarPainter(
      color: color,
      atRight: Directionality.of(context) == TextDirection.rtl,
    ),
    child: Padding(
      padding: const EdgeInsetsDirectional.only(
        start: QuoteBarPainter.barWidth + Spacing.md - Spacing.xxs,
      ),
      child: child,
    ),
  );
}

/// Paints a blockquote's leading bar as a slim capsule the full height of the
/// quote: visible, but quieter than the text beside it.
class QuoteBarPainter extends CustomPainter {
  const QuoteBarPainter({required this.color, this.atRight = false});

  static const double barWidth = 3;

  final Color color;
  final bool atRight;

  @override
  void paint(Canvas canvas, Size size) {
    if (size.height <= 0) return;
    canvas.drawRRect(
      RRect.fromRectAndRadius(
        Rect.fromLTWH(
          atRight ? size.width - barWidth : 0,
          0,
          barWidth,
          size.height,
        ),
        const Radius.circular(barWidth / 2),
      ),
      Paint()..color = color,
    );
  }

  @override
  bool shouldRepaint(QuoteBarPainter oldDelegate) =>
      oldDelegate.color != color || oldDelegate.atRight != atRight;
}

/// Configuration for a GitHub-style alert.
class AlertConfig {
  const AlertConfig({
    required this.color,
    required this.icon,
    required this.label,
  });

  final Color color;
  final IconData icon;
  final String label;
}
