import 'dart:convert';
import 'dart:ui' as ui;

import 'package:conduit_core/features/direct_connections/services/model_logo_catalog.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:flutter/foundation.dart' show ValueNotifier;
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_svg/flutter_svg.dart';

export 'package:conduit_core/features/direct_connections/services/model_logo_catalog.dart'
    show kModelLogoUrlScheme;

const String _kModelLogoDirectory = 'assets/model_logos';

/// The bundled models.dev logo catalog, loaded once at startup.
abstract final class ModelLogos {
  static Future<void>? _loading;

  /// Incremented whenever the installed catalog changes so widgets that build
  /// before [load] finishes can rebuild with resolved logos and display names.
  static final ValueNotifier<int> revision = ValueNotifier<int>(0);

  /// Loads `catalog.json`. Safe to call more than once; failures leave
  /// Direct models on the lettered avatar.
  static Future<void> load() => _loading ??= _load();

  /// The in-flight or completed future started by [load], or `null` when
  /// [load] has not been called (for example, in isolated widget tests).
  static Future<void>? get pendingLoad => _loading;

  static Future<void> _load() async {
    try {
      final json = await rootBundle.loadString(
        '$_kModelLogoDirectory/catalog.json',
      );
      installedModelLogoCatalog = ModelLogoCatalog.fromJson(
        jsonDecode(json) as Map<String, dynamic>,
      );
      revision.value++;
    } catch (error) {
      DebugLogger.warning(
        'model-logo-catalog-load-failed',
        scope: 'model-logos',
        data: {'errorType': error.runtimeType.toString()},
      );
    }
  }

  /// The avatar URL for a Direct [model] minted by this device, or `null`
  /// when its maker and provider are both unknown.
  static String? avatarUrlForDirectModel(Model model) =>
      directModelLogoAvatarUrl(model);

  /// Replaces the catalog, for tests.
  static void debugSetCatalog(ModelLogoCatalog? catalog) {
    installedModelLogoCatalog = catalog;
    _loading = catalog == null ? null : Future.value();
    revision.value++;
  }
}

/// Emits a new revision once [ModelLogos.load] installs the bundled catalog
/// (or a test swaps it via [ModelLogos.debugSetCatalog]).
final modelLogoCatalogRevisionProvider =
    NotifierProvider<ModelLogoCatalogRevisionNotifier, int>(
      ModelLogoCatalogRevisionNotifier.new,
    );

class ModelLogoCatalogRevisionNotifier extends Notifier<int> {
  @override
  int build() {
    void onChange() {
      state = ModelLogos.revision.value;
    }

    ModelLogos.revision.addListener(onChange);
    ref.onDispose(() => ModelLogos.revision.removeListener(onChange));
    return ModelLogos.revision.value;
  }
}

/// The logo id in a `modellogo:` avatar URL, or `null` for other URLs.
String? modelLogoIdFromUrl(String? url) {
  final trimmed = url?.trim();
  if (trimmed == null || !trimmed.startsWith(kModelLogoUrlScheme)) {
    return null;
  }
  final id = trimmed.substring(kModelLogoUrlScheme.length);
  return RegExp(r'^[a-z0-9][a-z0-9._-]*$').hasMatch(id) ? id : null;
}

String modelLogoAssetPath(String id) => '$_kModelLogoDirectory/$id.svg';

/// Renders a logo as a square PNG for surfaces that can't draw SVG (the
/// native iOS model picker). Monochrome logos take [color]; the logo fills
/// [logoFraction] of the square so it sits inset on the avatar plate.
///
/// Results are cached per logo, color and size, so reopening the picker
/// doesn't re-render them.
Future<Uint8List?> rasterizeModelLogo(
  String id, {
  required Color color,
  int pixelSize = 96,
  double logoFraction = 0.8,
}) => _rasterCache.putIfAbsent(
  '$id|${color.toARGB32()}|$pixelSize|$logoFraction',
  () => _rasterizeModelLogo(id, color, pixelSize, logoFraction),
);

final Map<String, Future<Uint8List?>> _rasterCache = {};

Future<Uint8List?> _rasterizeModelLogo(
  String id,
  Color color,
  int pixelSize,
  double logoFraction,
) async {
  try {
    final info = await vg.loadPicture(
      SvgAssetLoader(
        modelLogoAssetPath(id),
        theme: SvgTheme(currentColor: color),
      ),
      null,
    );
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final side = pixelSize.toDouble();
    final logoSide = side * logoFraction;
    final source = info.size;
    if (source.isEmpty) return null;
    final scale =
        logoSide /
        (source.width > source.height ? source.width : source.height);
    canvas
      ..translate(
        (side - source.width * scale) / 2,
        (side - source.height * scale) / 2,
      )
      ..scale(scale)
      ..drawPicture(info.picture);
    info.picture.dispose();
    final image = await recorder.endRecording().toImage(pixelSize, pixelSize);
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return bytes?.buffer.asUint8List();
  } catch (_) {
    return null;
  }
}
