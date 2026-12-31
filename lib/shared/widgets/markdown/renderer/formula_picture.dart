import 'dart:async';
import 'dart:collection';

import 'package:flutter/widgets.dart';
import 'package:flutter_svg/flutter_svg.dart';

import '../answer_keeper.dart';

/// The [svg] of a formula, drawn in [color] at the size of the text around it.
///
/// Its [source] stands in its place until the picture is decoded: a widget that
/// decodes its own shows an empty place for some frames, each time it is built.
class FormulaPicture extends StatefulWidget {
  const FormulaPicture({
    required this.svg,
    required this.color,
    required this.fontSize,
    required this.source,
    super.key,
  });

  final String svg;
  final Color color;
  final double fontSize;
  final Widget source;

  static const _kept = 200;
  static final _loaded = LinkedHashMap<(String, Color), PictureInfo>();
  static final _loading = <(String, Color), Future<void>>{};

  /// Whether [svg] can be drawn in [color] in the frame it is placed in.
  static bool isLoaded(String svg, Color color) =>
      _loaded.containsKey((svg, color));

  /// Completes once no picture is being decoded.
  @visibleForTesting
  static Future<void> get settled => Future.wait(_loading.values);

  static Future<void> _load((String, Color) key) => _loading[key] ??= () async {
    try {
      final picture = await vg.loadPicture(
        // For what names no colour of its own.
        SvgStringLoader(key.$1, theme: SvgTheme(currentColor: key.$2)),
        null,
      );
      // Left to the garbage collector: one still on screen is painted.
      if (_loaded.length >= _kept) _loaded.remove(_loaded.keys.first);
      _loaded[key] = picture;
    } finally {
      _loading.remove(key)?.ignore();
    }
  }();

  @override
  State<FormulaPicture> createState() => _FormulaPictureState();
}

class _FormulaPictureState extends State<FormulaPicture> {
  PictureInfo? _picture;

  @override
  void initState() {
    super.initState();
    _take();
  }

  @override
  void didUpdateWidget(FormulaPicture oldWidget) {
    super.didUpdateWidget(oldWidget);
    // The earlier picture stays until one in another colour is there.
    if (widget.svg != oldWidget.svg || widget.color != oldWidget.color) _take();
  }

  void _take() {
    final key = (widget.svg, widget.color);
    if (FormulaPicture._loaded[key] case final picture?) {
      _picture = picture;
      return;
    }
    FormulaPicture._load(key).then(
      (_) {
        if (!mounted || key != (widget.svg, widget.color)) return;
        setState(() => _picture = FormulaPicture._loaded[key]);
      },
      onError: (Object _) {
        if (mounted) FormulaInTheMaking.done(context);
      },
    );
  }

  /// MathJax gives its sizes in `ex`, about half the size of the font. Read as
  /// they are, they would be the picture's own units, thousands of them.
  double? _exToPixels(String side) {
    final ex = RegExp(' $side="([\\d.]+)ex"').firstMatch(widget.svg)?[1];
    return switch (double.tryParse(ex ?? '')) {
      final ex? => ex * widget.fontSize * 0.5,
      null => null,
    };
  }

  @override
  Widget build(BuildContext context) {
    final picture = _picture;
    if (picture == null) return widget.source;
    FormulaInTheMaking.done(context);
    final height = _exToPixels('height') ?? widget.fontSize * 1.5;
    final width =
        _exToPixels('width') ??
        height * picture.size.width / picture.size.height;
    return DrawnFormula(
      source: widget.source,
      drawn: CustomPaint(
        size: Size(width, height),
        painter: _FormulaPainter(picture),
      ),
    );
  }
}

class _FormulaPainter extends CustomPainter {
  const _FormulaPainter(this.picture);

  final PictureInfo picture;

  @override
  void paint(Canvas canvas, Size size) {
    if (picture.size.isEmpty) return;
    final scale = applyBoxFit(BoxFit.contain, picture.size, size).destination;
    canvas
      ..translate(
        (size.width - scale.width) / 2,
        (size.height - scale.height) / 2,
      )
      ..scale(
        scale.width / picture.size.width,
        scale.height / picture.size.height,
      )
      ..drawPicture(picture.picture);
  }

  @override
  bool shouldRepaint(_FormulaPainter oldDelegate) =>
      !identical(picture, oldDelegate.picture);
}
