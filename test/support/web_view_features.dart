import 'package:flutter_inappwebview/flutter_inappwebview.dart';

/// A device whose web view runs a script before the page's own, or one that
/// may not.
final class TestWebViewFeatures extends PlatformWebViewFeature {
  TestWebViewFeatures({required this.scriptsFirst})
    : super.implementation(const PlatformWebViewFeatureCreationParams());

  final bool scriptsFirst;

  @override
  Future<bool> isFeatureSupported(WebViewFeature feature) async =>
      scriptsFirst && feature == WebViewFeature.DOCUMENT_START_SCRIPT;
}
