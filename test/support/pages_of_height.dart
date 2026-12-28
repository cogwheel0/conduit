import 'package:conduit_core/features/web_embed/web_embed_document.dart'
    show kWebEmbedHeightHandler;
import 'package:flutter/widgets.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_test/flutter_test.dart';

const pageOfHeightKey = ValueKey('page');

/// Plays the web view plugin until the test is over.
PagesOfHeight installPages() {
  final webViews = PagesOfHeight();
  final previous = InAppWebViewPlatform.instance;
  InAppWebViewPlatform.instance = webViews;
  addTearDown(() {
    if (previous != null) InAppWebViewPlatform.instance = previous;
  });
  return webViews;
}

/// Web views whose pages say when their height changed, and what it is.
final class PagesOfHeight extends InAppWebViewPlatform {
  final pages = <PageOfHeight>[];
  double nextHeight = 0;

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) => _PageOfHeightView(params, this);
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
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => height;
}
