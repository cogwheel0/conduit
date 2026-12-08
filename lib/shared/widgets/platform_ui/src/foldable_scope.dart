import 'package:cupertino_native_better/cupertino_native_better.dart';
import 'package:flutter/widgets.dart';

import 'popup_anchor.dart';

/// The physical edge of the window down which iOS runs its system bar strip
/// on iPhone Duo: on the cover display, and on the inner one in landscape.
enum SystemBarEdge { left, right }

/// Publishes a foldable iPhone's fold, camera and status cluster to
/// [MediaQueryData.displayFeatures], where Flutter's dialogs and the docked
/// sidebar look for them, and tells [isFoldablePhoneOf] whether the device
/// folds and [systemBarEdgeOf] where the system bar strip runs.
///
/// Where the strip holds the status bar, the window reports no top inset,
/// but iOS keeps its own bars [stripTopInset] below the top edge; the scope
/// gives the app that inset, so its bars sit where native ones do.
///
/// Android puts its folds there itself, and anywhere without a hinge this
/// passes [child] through.
class FoldableScope extends StatelessWidget {
  const FoldableScope({super.key, required this.child});

  final Widget child;

  /// How far below the window's top edge iOS starts its bars beside the
  /// strip, measured on the iPhone Duo simulator (iOS 27.2) in Files,
  /// Health and Photos on both displays.
  static const double stripTopInset = 24;

  /// Whether the app runs on a foldable iPhone, on either display.
  ///
  /// Each of these rebuilds [context] only when its answer changes, not as
  /// the hinge moves.
  static bool isFoldablePhoneOf(BuildContext context) =>
      _of(context)?.foldable ?? false;

  /// The edge of the window down which the system bar strip runs, or null
  /// where the status bar runs across the top.
  ///
  /// Read from the whole window, so a pane gets it too, also one that does
  /// not reach the strip.
  static SystemBarEdge? systemBarEdgeOf(BuildContext context) =>
      _of(context)?.barEdge;

  static _FoldableWindowScope? _of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<_FoldableWindowScope>();

  @override
  Widget build(BuildContext context) {
    trackPopupAnchorTouches();
    return CNFoldableScope(
      child: ValueListenableBuilder<CNFoldableState>(
        valueListenable: CNFoldable.state,
        builder: (context, state, child) {
          final barEdge = switch (state.verticalBarSide) {
            CNVerticalBarSide.left => SystemBarEdge.left,
            CNVerticalBarSide.right => SystemBarEdge.right,
            CNVerticalBarSide.none => null,
          };
          final data = MediaQuery.of(context);
          final top = barEdge != null && data.viewPadding.top == 0
              ? stripTopInset
              : 0.0;
          return _FoldableWindowScope(
            foldable: state.isFoldable,
            barEdge: barEdge,
            // Always here, so the app keeps its state as the strip comes and
            // goes with the pose.
            child: MediaQuery(
              data: top == 0
                  ? data
                  : data.copyWith(
                      padding: data.padding.copyWith(top: top),
                      viewPadding: data.viewPadding.copyWith(top: top),
                    ),
              child: child!,
            ),
          );
        },
        child: child,
      ),
    );
  }
}

class _FoldableWindowScope extends InheritedWidget {
  const _FoldableWindowScope({
    required this.foldable,
    required this.barEdge,
    required super.child,
  });

  final bool foldable;
  final SystemBarEdge? barEdge;

  @override
  bool updateShouldNotify(_FoldableWindowScope oldWidget) =>
      foldable != oldWidget.foldable || barEdge != oldWidget.barEdge;
}
