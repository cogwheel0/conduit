import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// A device whose web view runs a script before the page's own, or one that
/// may not.
final class TestWebViewFeatures extends PlatformWebViewFeature {
  TestWebViewFeatures({required this.scriptsFirst, this.answers})
    : super.implementation(const PlatformWebViewFeatureCreationParams());

  final bool scriptsFirst;

  /// Holds the answer back until it completes.
  final Future<void>? answers;

  @override
  Future<bool> isFeatureSupported(WebViewFeature feature) async {
    await answers;
    return scriptsFirst && feature == WebViewFeature.DOCUMENT_START_SCRIPT;
  }
}
