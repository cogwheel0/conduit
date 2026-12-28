import 'package:freezed_annotation/freezed_annotation.dart';

part 'diagrams.freezed.dart';
part 'diagrams.g.dart';

/// Params for `diagrams.render`: a Mermaid diagram's source, as a fenced
/// `mermaid` block in an answer carries it.
@freezed
abstract class DiagramQuery with _$DiagramQuery {
  const factory DiagramQuery({
    required String code,

    /// In Mermaid's dark theme, as the phone draws a diagram in dark mode.
    @Default(false) bool dark,
  }) = _DiagramQuery;

  factory DiagramQuery.fromJson(Map<String, dynamic> json) =>
      _$DiagramQueryFromJson(json);
}

/// Reply to `diagrams.render`: the diagram laid out by the engine the
/// phone's Flutter page draws with (`third_party/mermaid`), resolved to
/// shapes and text in points, y down, to draw in [ops]' order. A host draws
/// what it is told: no layout or styling is left to it.
@freezed
abstract class DiagramSceneDto with _$DiagramSceneDto {
  const factory DiagramSceneDto({
    required double width,
    required double height,

    /// The diagram's own background, as 0xAARRGGBB, when it sets one.
    int? background,
    @Default(<DiagramOpDto>[]) List<DiagramOpDto> ops,
  }) = _DiagramSceneDto;

  factory DiagramSceneDto.fromJson(Map<String, dynamic> json) =>
      _$DiagramSceneDtoFromJson(json);
}

/// What a [DiagramOpDto] draws.
enum DiagramOpKind {
  /// A rectangle in its box, with corner radii.
  rect,

  /// An ellipse filling its box (a circle when it is square).
  ellipse,

  /// A path ([DiagramOpDto.path]).
  path,

  /// Text, its lines broken to fit its box's width, drawn inside the box.
  text,
}

enum DiagramTextAlign { left, center, right }

/// One thing a diagram draws. One flat record for every [DiagramOpKind]:
/// [kind] says which fields are set. Colours are 0xAARRGGBB.
@freezed
abstract class DiagramOpDto with _$DiagramOpDto {
  const factory DiagramOpDto({
    required DiagramOpKind kind,

    /// `rect`, `ellipse`, `text`: its box.
    double? x,
    double? y,
    double? width,
    double? height,

    /// `rect`: its corner radii.
    double? rx,
    double? ry,

    /// `path`: SVG path data in absolute `M`, `L`, `C`, `Q` and `Z`
    /// commands only, numbers separated by spaces.
    String? path,

    /// A shape's fill, or the colour of `text`.
    int? fill,

    /// A shape's fill as a linear gradient, over [fill].
    DiagramGradientDto? gradient,

    /// A shape's outline: its colour, width and dash pattern (on, off, ...).
    int? stroke,
    double? strokeWidth,
    List<double>? dash,

    /// `text`: what it says (may hold line breaks) and how.
    String? text,
    double? fontSize,
    int? fontWeight,
    @Default(false) bool italic,
    @Default(false) bool underline,
    DiagramTextAlign? align,

    /// `text`: degrees clockwise about its box's centre.
    double? rotation,
  }) = _DiagramOpDto;

  factory DiagramOpDto.fromJson(Map<String, dynamic> json) =>
      _$DiagramOpDtoFromJson(json);
}

/// A linear gradient from (x1, y1) to (x2, y2), its colours evenly spaced.
@freezed
abstract class DiagramGradientDto with _$DiagramGradientDto {
  const factory DiagramGradientDto({
    required double x1,
    required double y1,
    required double x2,
    required double y2,
    required List<int> colors,
  }) = _DiagramGradientDto;

  factory DiagramGradientDto.fromJson(Map<String, dynamic> json) =>
      _$DiagramGradientDtoFromJson(json);
}
