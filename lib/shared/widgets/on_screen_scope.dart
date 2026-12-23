import 'package:flutter/widgets.dart';

/// Whether what is below is on screen, where it stays built while it is not: a
/// closed drawer's panel, a layer behind another.
class OnScreenScope extends InheritedWidget {
  const OnScreenScope({
    super.key,
    required this.onScreen,
    required super.child,
  });

  final bool onScreen;

  /// Also false in a tab or under a page that has its tickers muted.
  static bool of(BuildContext context) =>
      TickerMode.valuesOf(context).enabled &&
      (context.dependOnInheritedWidgetOfExactType<OnScreenScope>()?.onScreen ??
          true);

  @override
  bool updateShouldNotify(OnScreenScope oldWidget) =>
      onScreen != oldWidget.onScreen;
}
