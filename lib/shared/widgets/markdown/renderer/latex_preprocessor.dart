import 'package:material_ui/material_ui.dart';
import 'package:flutter_tex/flutter_tex.dart';

import '../../horizontal_gesture_ownership.dart';
import '../answer_keeper.dart';
import 'formula_picture.dart';
import 'latex_rendering_server.dart';

export 'package:conduit_core/features/chat/views/latex_preprocessor.dart';

abstract final class LatexRenderer {
  /// Builds a Flutter widget for the given TeX expression.
  ///
  /// Uses [Math2SVG] from `flutter_tex` (MathJax-powered) for
  /// broader LaTeX coverage. The [formulaWidgetBuilder] callback
  /// parses the `ex`-unit height from the MathJax SVG output and
  /// converts it to logical pixels so the expression scales with
  /// the surrounding text. What names no color of its own is in the
  /// current text color. A formula MathJax can't draw shows its source.
  /// Block math is wrapped in a horizontal [SingleChildScrollView].
  static Widget buildLatexWidget(
    String tex, {
    required TextStyle textStyle,
    required bool isBlock,
    Future<void>? startupFuture,
  }) {
    final color = textStyle.color ?? Colors.black;
    final baseFontSize = textStyle.fontSize ?? 14.0;

    Widget buildMath() {
      return Math2SVG(
        math: tex,
        // `flutter_tex` caches rendered SVGs internally; keep alive preserves
        // that state for still-mounted formulas so scrolling back through a
        // math-heavy transcript re-shows the rendered SVG instead of flashing
        // the plain-text fallback and shifting row extents mid-scroll.
        wantKeepAlive: true,
        loadingWidgetBuilder: (_) => _buildLatexFallback(tex, textStyle),
        errorWidgetBuilder: (context, _) {
          FormulaInTheMaking.done(context);
          return _buildLatexFallback(tex, textStyle);
        },
        formulaWidgetBuilder: (context, svg) {
          // MathJax draws its complaint, on a box in the text's colour.
          if (svg.contains('data-mml-node="merror"')) {
            FormulaInTheMaking.done(context);
            return _buildLatexFallback(tex, textStyle);
          }
          return FormulaPicture(
            svg: svg,
            color: color,
            fontSize: MediaQuery.textScalerOf(context).scale(baseFontSize),
            source: _buildLatexFallback(tex, textStyle),
          );
        },
      );
    }

    // The same tree before and after the engine has started: another one would
    // throw away what is drawn.
    final started = LatexRenderingServer.isStarted;
    final math = FutureBuilder<void>(
      future: started
          ? null
          : startupFuture ?? LatexRenderingServer.ensureStarted(),
      builder: (context, snapshot) {
        final ready =
            snapshot.connectionState == ConnectionState.done &&
            !snapshot.hasError;
        return started || ready || LatexRenderingServer.isStarted
            ? buildMath()
            : _buildLatexFallback(tex, textStyle);
      },
    );

    final placed = _wrapLatexWidget(math, isBlock: isBlock);
    return FormulaInTheMaking(
      isDrawn: switch (TeXRenderingServer.getCachedSVG(
        tex,
        MathInputType.teX,
      )) {
        final svg? => FormulaPicture.isLoaded(svg, color),
        null => false,
      },
      child: placed,
    );
  }

  static Widget _wrapLatexWidget(Widget child, {required bool isBlock}) {
    if (!isBlock) return child;
    return HorizontalScrollGestureBoundary(
      child: LayoutBuilder(
        builder: (context, constraints) => SingleChildScrollView(
          scrollDirection: Axis.horizontal,
          child: ConstrainedBox(
            constraints: BoxConstraints(minWidth: constraints.maxWidth),
            child: Center(child: child),
          ),
        ),
      ),
    );
  }

  static Widget _buildLatexFallback(String tex, TextStyle textStyle) =>
      Text(tex, style: textStyle, textDirection: TextDirection.ltr);
}
