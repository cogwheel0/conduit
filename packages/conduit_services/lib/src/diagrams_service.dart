import 'dart:async';
import 'dart:collection';
import 'dart:isolate';

import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:mermaid_core/mermaid_core.dart' as mermaid;

import 'mermaid_scene.dart';

/// Lays out one diagram, or throws [RpcError]: what [DiagramsService] runs,
/// in an isolate it may kill.
typedef DiagramLayout = Future<DiagramSceneDto> Function(DiagramQuery query);

/// `diagrams.render`: an answer's Mermaid diagram laid out by the engine
/// the phone's Flutter page draws with, as a scene a host only paints.
///
/// The source comes from a model, so it is bounded: [maxCodeLength]
/// characters before anything runs, [maxOps] things drawn, a picture within
/// [maxSide] and [maxArea], and [limit] to
/// lay out, in an isolate of its own that is killed at the limit, so a
/// diagram that would never finish holds neither the host's isolate nor a
/// thread. At most [maxRunning] lay out at once; the rest wait their turn.
/// Laid-out scenes are kept by source and theme, so a diagram scrolled back
/// to costs nothing.
final class DiagramsService {
  DiagramsService({
    this.limit = const Duration(seconds: 3),
    DiagramLayout? layout,
  }) : _layout = layout ?? ((query) => _inIsolate(query, limit));

  static const int maxCodeLength = 20000;
  static const int maxOps = 3000;

  /// A scene past these, in points, is more than any host usefully draws:
  /// a side, and the whole.
  static const double maxSide = 8000;
  static const double maxArea = 16000000;
  static const int maxRunning = 2;
  static const int _kept = 32;

  final Duration limit;
  final DiagramLayout _layout;
  final LinkedHashMap<(String, bool), DiagramSceneDto> _scenes =
      LinkedHashMap<(String, bool), DiagramSceneDto>();
  final Queue<Completer<void>> _waiting = Queue<Completer<void>>();
  int _running = 0;

  Future<DiagramSceneDto> render(DiagramQuery query) async {
    if (query.code.length > maxCodeLength) {
      throw _refused('tooLarge', 'over $maxCodeLength characters');
    }
    final key = (query.code, query.dark);
    final kept = _scenes.remove(key);
    if (kept != null) return _scenes[key] = kept;
    if (_running >= maxRunning) {
      final turn = Completer<void>();
      _waiting.add(turn);
      await turn.future;
    }
    _running++;
    try {
      final scene = await _layout(query).timeout(
        limit,
        onTimeout: () => throw const RpcError(
          code: ConduitErrorCodes.timeout,
          debugMessage: 'the diagram took too long to lay out',
        ),
      );
      _scenes[key] = scene;
      if (_scenes.length > _kept) _scenes.remove(_scenes.keys.first);
      return scene;
    } finally {
      _running--;
      if (_waiting.isNotEmpty) _waiting.removeFirst().complete();
    }
  }

  /// Lays out [query] in a new isolate, killed once it answers or at
  /// [limit], whichever is first.
  static Future<DiagramSceneDto> _inIsolate(
    DiagramQuery query,
    Duration limit,
  ) async {
    final answer = ReceivePort();
    final isolate = await Isolate.spawn(_entry, (
      answer.sendPort,
      query.code,
      query.dark,
    ), onExit: answer.sendPort);
    try {
      final reply = await answer.first.timeout(
        limit,
        onTimeout: () => throw const RpcError(
          code: ConduitErrorCodes.timeout,
          debugMessage: 'the diagram took too long to lay out',
        ),
      );
      return switch (reply) {
        final DiagramSceneDto scene => scene,
        (final String reason, final String message, final int? line) =>
          throw _refused(reason, message, line: line),
        _ => throw const RpcError(
          code: ConduitErrorCodes.internal,
          debugMessage: 'the diagram layout ended without an answer',
        ),
      };
    } finally {
      isolate.kill(priority: Isolate.immediate);
      answer.close();
    }
  }

  static void _entry((SendPort, String, bool) job) {
    final (port, code, dark) = job;
    Object reply;
    try {
      reply = layOut(code, dark: dark);
    } on RpcError catch (error) {
      reply = (error.args['reason'] ?? 'syntax', error.debugMessage, null);
    } on mermaid.MermaidParseException catch (error) {
      reply = ('syntax', error.message, error.line);
    } on UnsupportedError catch (error) {
      reply = ('unsupported', error.message ?? 'not a diagram it draws', null);
    } on Object catch (error) {
      // The engine's own failure on input it did not expect.
      reply = ('syntax', '$error', null);
    }
    port.send(reply);
  }

  static const _measurer = mermaid.ApproximateTextMeasurer();

  /// [code] laid out and flattened to what a host draws, in order. Throws
  /// what the engine throws, and `tooLarge` past [maxOps].
  static DiagramSceneDto layOut(String code, {required bool dark}) {
    final scene = layOutMermaid(code, measurer: _measurer, dark: dark);
    final size = scene.size;
    if (size.width > maxSide ||
        size.height > maxSide ||
        size.width * size.height > maxArea) {
      throw _refused('tooLarge', 'a picture too large to draw');
    }
    final ops = <DiagramOpDto>[];
    void add(mermaid.SceneNode node) {
      if (ops.length > maxOps) {
        throw _refused('tooLarge', 'over $maxOps things to draw');
      }
      switch (node) {
        case mermaid.SceneGroup(:final children):
          // Its link and tooltip are the model's: not followed or shown.
          children.forEach(add);
        case mermaid.SceneShape(:final geometry, :final fill, :final stroke):
          ops.add(_shape(geometry, fill, stroke));
        case mermaid.SceneText():
          ops.add(_text(node));
      }
    }

    scene.nodes.forEach(add);
    if (ops.length > maxOps) {
      throw _refused('tooLarge', 'over $maxOps things to draw');
    }
    // The engine reads sizes from the source (`stroke-width: 9…9px`), and
    // one too large for a double is not a number JSON can carry.
    if (![scene.size.width, scene.size.height].every(_finite) ||
        !ops.every(_sendable)) {
      throw _refused('syntax', 'a size that is not a number');
    }
    return DiagramSceneDto(
      width: scene.size.width,
      height: scene.size.height,
      background: scene.background?.value,
      ops: ops,
    );
  }

  static bool _finite(double? value) => value == null || value.isFinite;

  static final RegExp _notPath = RegExp('[^MLCQZ0-9. -]');

  static bool _sendable(DiagramOpDto op) {
    final gradient = op.gradient;
    return [
          op.x, op.y, op.width, op.height, op.rx, op.ry, //
          op.strokeWidth, op.fontSize, op.rotation, ...?op.dash,
          gradient?.x1, gradient?.y1, gradient?.x2, gradient?.y2,
        ].every(_finite) &&
        !(op.path?.contains(_notPath) ?? false);
  }

  static DiagramOpDto _shape(
    mermaid.ShapeGeometry geometry,
    mermaid.Fill? fill,
    mermaid.Stroke? stroke,
  ) {
    final gradient = fill?.gradient;
    final op = DiagramOpDto(
      kind: DiagramOpKind.path,
      fill: fill?.color.value,
      gradient: gradient == null
          ? null
          : DiagramGradientDto(
              x1: gradient.from.x,
              y1: gradient.from.y,
              x2: gradient.to.x,
              y2: gradient.to.y,
              colors: [for (final color in gradient.colors) color.value],
            ),
      stroke: stroke?.color.value,
      strokeWidth: stroke?.width,
      dash: stroke?.dash,
    );
    return switch (geometry) {
      mermaid.RectGeometry(:final rect, :final rx, :final ry) => op.copyWith(
        kind: DiagramOpKind.rect,
        x: rect.left,
        y: rect.top,
        width: rect.width,
        height: rect.height,
        rx: rx,
        ry: ry,
      ),
      mermaid.CircleGeometry(:final center, :final radius) => op.copyWith(
        kind: DiagramOpKind.ellipse,
        x: center.x - radius,
        y: center.y - radius,
        width: radius * 2,
        height: radius * 2,
      ),
      mermaid.EllipseGeometry(:final center, :final rx, :final ry) =>
        op.copyWith(
          kind: DiagramOpKind.ellipse,
          x: center.x - rx,
          y: center.y - ry,
          width: rx * 2,
          height: ry * 2,
        ),
      mermaid.PolygonGeometry(:final points) => op.copyWith(
        path: points.isEmpty
            ? ''
            : [
                'M ${_n(points.first.x)} ${_n(points.first.y)}',
                for (final p in points.skip(1)) 'L ${_n(p.x)} ${_n(p.y)}',
                'Z',
              ].join(' '),
      ),
      mermaid.PathGeometry(:final commands) => op.copyWith(
        path: [
          for (final command in commands)
            switch (command) {
              mermaid.MoveTo(:final p) => 'M ${_n(p.x)} ${_n(p.y)}',
              mermaid.LineTo(:final p) => 'L ${_n(p.x)} ${_n(p.y)}',
              mermaid.CubicTo(:final c1, :final c2, :final p) =>
                'C ${_n(c1.x)} ${_n(c1.y)} ${_n(c2.x)} ${_n(c2.y)} '
                    '${_n(p.x)} ${_n(p.y)}',
              mermaid.QuadTo(:final c, :final p) =>
                'Q ${_n(c.x)} ${_n(c.y)} ${_n(p.x)} ${_n(p.y)}',
              mermaid.ClosePath() => 'Z',
            },
        ].join(' '),
      ),
    };
  }

  /// [text] with the line breaks its box was made for: the engine leaves some
  /// labels in one line that it gave the height of two.
  static String _lines(mermaid.SceneText text) {
    final lineHeight =
        text.style.fontSize * mermaid.ApproximateTextMeasurer.lineHeightFactor;
    final fits = (text.bounds.height / lineHeight).round();
    if (text.text.split('\n').length >= fits) return text.text;
    double width(String line) => _measurer.measure(line, text.style).width;
    final lines = <String>[];
    for (final paragraph in text.text.split('\n')) {
      var line = '';
      for (final word in paragraph.split(' ')) {
        final longer = line.isEmpty ? word : '$line $word';
        if (line.isNotEmpty && width(longer) > text.bounds.width) {
          lines.add(line);
          line = word;
        } else {
          line = longer;
        }
      }
      lines.add(line);
    }
    return lines.join('\n');
  }

  static DiagramOpDto _text(mermaid.SceneText text) => DiagramOpDto(
    kind: DiagramOpKind.text,
    x: text.bounds.left,
    y: text.bounds.top,
    width: text.bounds.width,
    height: text.bounds.height,
    text: _lines(text),
    fontSize: text.style.fontSize,
    fontWeight: text.style.fontWeight,
    italic: text.style.italic,
    underline: text.underline,
    align: switch (text.align) {
      mermaid.TextAlignH.left => DiagramTextAlign.left,
      mermaid.TextAlignH.center => DiagramTextAlign.center,
      mermaid.TextAlignH.right => DiagramTextAlign.right,
    },
    rotation: text.rotation == 0 ? null : text.rotation,
    fill: text.color.value,
  );

  /// A coordinate in a path, to two places: a point's hundredth is below
  /// what a screen shows, and the path stays short.
  static String _n(double value) {
    final text = value.toStringAsFixed(2);
    final trimmed = text.contains('.')
        ? text.replaceFirst(RegExp(r'\.?0+$'), '')
        : text;
    return trimmed == '-0' ? '0' : trimmed;
  }

  static RpcError _refused(String reason, String message, {int? line}) =>
      RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: message,
        args: <String, String>{'reason': reason, 'line': ?line?.toString()},
      );
}
