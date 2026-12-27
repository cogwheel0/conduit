import 'package:material_ui/material_ui.dart';
import 'package:flutter_tex/flutter_tex.dart';

import '../../horizontal_gesture_ownership.dart';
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
        errorWidgetBuilder: (_, _) => _buildLatexFallback(tex, textStyle),
        formulaWidgetBuilder: (context, svg) {
          // MathJax draws its complaint, on a box in the text's colour.
          if (svg.contains('data-mml-node="merror"')) {
            return _buildLatexFallback(tex, textStyle);
          }
          final scaledFontSize = MediaQuery.textScalerOf(context)
              .scale(baseFontSize);
          final height = _svgExToPixels(svg, scaledFontSize);
          return SvgPicture.string(
            svg,
            height: height,
            fit: BoxFit.contain,
            alignment: Alignment.center,
            // For what names no colour of its own.
            theme: SvgTheme(currentColor: color),
          );
        },
      );
    }

    final math = LatexRenderingServer.isStarted
        ? buildMath()
        : FutureBuilder<void>(
            future: startupFuture ?? LatexRenderingServer.ensureStarted(),
            builder: (context, snapshot) {
              if (snapshot.connectionState != ConnectionState.done ||
                  snapshot.hasError) {
                return _buildLatexFallback(tex, textStyle);
              }
              return buildMath();
            },
          );

    return _wrapLatexWidget(math, isBlock: isBlock);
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

  /// Converts MathJax's SVG `ex`-unit height to logical pixels.
  ///
  /// MathJax outputs `<svg height="N.NNex" ...>` where `ex` is
  /// the font's x-height — roughly 0.5 × [fontSize]. Flutter's
  /// SVG renderer ignores unknown units and falls back to the raw
  /// viewBox, which is in thousands of internal units and renders
  /// huge. Parsing and scaling here keeps math proportional to
  /// the surrounding text.
  static double _svgExToPixels(String svg, double fontSize) {
    final match = RegExp(r'height="([\d.]+)ex"').firstMatch(svg);
    if (match == null) return fontSize * 1.5;
    final exValue = double.tryParse(match.group(1)!) ?? 1.5;
    return exValue * fontSize * 0.5;
  }
}
