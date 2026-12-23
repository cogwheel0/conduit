import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// How much of an avatar's circle its initials may fill across. Two wide
/// letters fit at every avatar's text size; what does not, as a joined emoji
/// that an old font draws as several people, is scaled down to it.
const double kAvatarInitialsWidth = 0.8;

/// Paints [initials] in [style], centred in the circle that fills [rect].
void paintAvatarInitials(
  Canvas canvas,
  Rect rect,
  String initials,
  TextStyle style,
) {
  final painter = TextPainter(
    text: TextSpan(text: initials, style: style),
    textDirection: TextDirection.ltr,
    maxLines: 1,
  )..layout();
  final scale = math.min(
    1.0,
    rect.width * kAvatarInitialsWidth / math.max(painter.width, 1),
  );
  canvas
    ..save()
    ..translate(rect.center.dx, rect.center.dy)
    ..scale(scale);
  painter.paint(canvas, Offset(-painter.width / 2, -painter.height / 2));
  canvas.restore();
  painter.dispose();
}
