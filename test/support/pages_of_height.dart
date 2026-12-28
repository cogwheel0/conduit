import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show kWebEmbedHeightHandler;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

import 'web_view_features.dart';

const pageOfHeightKey = ValueKey('page');

/// Web views whose pages say when their height changed, and what it is. The
/// test file itself puts them in the plugin's place.
final class PagesOfHeight extends InAppWebViewPlatform {
  final pages = <PageOfHeight>[];
  double nextHeight = 0;

  /// Android's web view, none for a device that has no such package.
  String? webViewVersion;

  @override
  PlatformWebViewFeature createPlatformWebViewFeatureStatic() =>
      TestWebViewFeatures(scriptsFirst: true);

  @override
  PlatformInAppWebViewController createPlatformInAppWebViewControllerStatic() =>
      _Package(webViewVersion);

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _PageOfHeightView(params, this);
}

final class _Package extends PlatformInAppWebViewController {
  _Package(this.version)
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: null),
      );

  final String? version;

  @override
  Future<WebViewPackageInfo?> getCurrentWebViewPackage() async =>
      version == null ? null : WebViewPackageInfo(versionName: version);
}

final class _PageOfHeightView extends PlatformInAppWebViewWidget {
  _PageOfHeightView(super.params, this.webViews) : super.implementation();

  final PagesOfHeight webViews;

  @override
  Widget build(BuildContext context) => _Created(() {
    final page = PageOfHeight(webViews.nextHeight);
    webViews.pages.add(page);
    params.onWebViewCreated!(page);
  });

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

/// Calls [created] once, after its first frame, as a platform view does.
final class _Created extends StatefulWidget {
  const _Created(this.created);

  final VoidCallback created;

  @override
  State<_Created> createState() => _CreatedState();
}

final class _CreatedState extends State<_Created> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => widget.created());
  }

  @override
  Widget build(BuildContext context) =>
      const SizedBox.expand(key: pageOfHeightKey);
}

final class PageOfHeight extends Fake implements InAppWebViewController {
  PageOfHeight(this.height);

  /// What it was given to show.
  String? document;

  /// The address it was sent to, whose page the app answers with.
  Uri? address;

  final double height;
  final _handlers = <String, Function>{};

  void speak() => tell(kWebEmbedHeightHandler, []);

  void tell(String handler, List<dynamic> arguments) =>
      (_handlers[handler]! as dynamic Function(List<dynamic>))(arguments);

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required Function callback,
  }) => _handlers[handlerName] = callback;

  @override
  Future<void> loadData({
    required String data,
    String mimeType = 'text/html',
    String encoding = 'utf8',
    WebUri? baseUrl,
    Uri? androidHistoryUrl,
    WebUri? historyUrl,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async => document = data;

  @override
  Future<void> loadUrl({
    required URLRequest urlRequest,
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async => address = urlRequest.url;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => height;
}
