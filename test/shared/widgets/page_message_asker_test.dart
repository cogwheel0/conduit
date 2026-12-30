import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/deferred_embedded_preview.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/page_message_asker.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/embed_rule.dart';

final class _Active extends ActiveConversationNotifier {
  @override
  Conversation? build() => Conversation(
    id: 'c1',
    title: 'Chat',
    createdAt: DateTime(2026),
    updatedAt: DateTime(2026),
  );
}

final class _WebViews extends InAppWebViewPlatform {
  final built = <PlatformInAppWebViewWidgetCreationParams>[];

  @override
  PlatformInAppWebViewWidget createPlatformInAppWebViewWidget(
    PlatformInAppWebViewWidgetCreationParams params,
  ) {
    built.add(params);
    return _WebView(params);
  }
}

final class _WebView extends PlatformInAppWebViewWidget {
  _WebView(super.params) : super.implementation();

  @override
  Widget build(BuildContext context) => const SizedBox.expand();

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

final class _Page extends PlatformInAppWebViewController {
  _Page()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'embed'),
      );

  final handlers = <String, Function>{};
  String document = '';

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required Function callback,
  }) => handlers[handlerName] = callback;

  @override
  Future<void> loadData({
    required String data,
    String mimeType = 'text/html',
    String encoding = 'utf8',
    WebUri? baseUrl,
    @Deprecated('Use historyUrl instead') Uri? androidHistoryUrl,
    WebUri? historyUrl,
    @Deprecated('Use allowingReadAccessTo instead')
    Uri? iosAllowingReadAccessTo,
    WebUri? allowingReadAccessTo,
  }) async => document = data;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async => null;

  void asks(Object? text, {bool mainFrame = true}) {
    final origin = WebUri('https://embed.conduit.local');
    (handlers['conduitEmbedAsk']! as JavaScriptHandlerFunction)(
      JavaScriptHandlerFunctionData(
        args: [text],
        isMainFrame: mainFrame,
        origin: origin,
        requestUrl: origin,
      ),
    );
  }
}

void main() {
  late _WebViews webViews;
  late ProviderContainer container;
  late List<String> sent;

  setUp(() {
    holdEmbedsAsAtStart()();
    final previous = InAppWebViewPlatform.instance;
    webViews = _WebViews();
    InAppWebViewPlatform.instance = webViews;
    addTearDown(() {
      if (previous != null) InAppWebViewPlatform.instance = previous;
    });
    sent = [];
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(null),
        activeConversationProvider.overrideWith(_Active.new),
      ],
    );
    addTearDown(container.dispose);
  });

  /// The page of a tool, open from the start, where the chat [takes] a message.
  Future<_Page> open(
    WidgetTester tester, {
    String source = '<button>And low water?</button>',
    bool takes = true,
    bool opensItself = false,
  }) async {
    Future<bool> send(String text) async {
      sent.add(text);
      return true;
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: PageMessageAsker(
              page: ('a1|embed:0', source),
              sender: () => takes ? send : null,
              child: WebContentEmbed(
                source: source,
                opensItself: opensItself,
                deferUntilExpanded: opensItself,
                initiallyExpanded: !opensItself,
                debugTreatAsSupported: true,
              ),
            ),
          ),
        ),
      ),
    );
    final before = webViews.built.length;
    for (var i = 0; i < 6 && webViews.built.length == before; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    final page = _Page();
    webViews.built.last.onWebViewCreated!(
      InAppWebViewController.fromPlatform(platform: page),
    );
    await tester.pump();
    return page;
  }

  /// The page's spinner turns for as long as its page is not there.
  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  final question = find.text('Send this message from the answer?');

  testWidgets('what a page asks to send goes once the person sends it, and '
      'after a No it asks no more, also started again', (tester) async {
    var page = await open(tester);
    check(page.document).contains('input:prompt:submit');
    check(
      webViews.built.last.initialSettings!.javaScriptHandlersForMainFrameOnly,
    ).equals(true);

    page.asks('And low water?', mainFrame: false);
    page.asks(7);
    await settle(tester);
    expect(question, findsNothing);

    page.asks('And low water?');
    await settle(tester);
    expect(question, findsOneWidget);
    expect(find.text('And low water?'), findsOneWidget);
    check(sent).isEmpty();
    await tester.tap(find.text('Send'));
    await settle(tester);
    check(sent).deepEquals(['And low water?']);

    page.asks('And tomorrow?');
    await settle(tester);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    page.asks('And tomorrow?');
    await settle(tester);
    expect(question, findsNothing);
    page = await open(tester);
    page.asks('And tomorrow?');
    await settle(tester);
    expect(question, findsNothing);
    check(sent).deepEquals(['And low water?']);

    // Another version of the answer can have another page in the same place.
    page = await open(tester, source: '<button>And tomorrow?</button>');
    page.asks('And tomorrow?');
    await settle(tester);
    expect(question, findsOneWidget);
  });

  testWidgets('a page that opened itself asks too, and stays meanwhile', (
    tester,
  ) async {
    debugForgetWebViewHoldsPages();
    debugForgetSelfOpeningPages();
    debugResetEmbeddedPreviewBudget();
    final page = await open(tester, opensItself: true);
    await settle(tester);
    check(debugActiveEmbeddedPreviewCount).equals(1);
    check(
      webViews.built.last.initialData!.data,
    ).contains('input:prompt:submit');

    page.asks('And low water?');
    await settle(tester);
    expect(question, findsOneWidget);
    check(debugActiveEmbeddedPreviewCount).equals(1);
    await tester.tap(find.text('Send'));
    await settle(tester);
    check(sent).deepEquals(['And low water?']);
    check(debugActiveEmbeddedPreviewCount).equals(1);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(heldWebViewTurnLimit);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a question that went with its page was no No', (tester) async {
    var page = await open(tester);
    page.asks('And low water?');
    await settle(tester);
    expect(question, findsOneWidget);

    page = await open(tester);
    expect(question, findsNothing);
    page.asks('And low water?');
    await settle(tester);
    expect(question, findsOneWidget);
    check(sent).isEmpty();
  });

  testWidgets('where no message may be sent, nothing is asked', (tester) async {
    final page = await open(tester, takes: false);
    page.asks('And low water?');
    await settle(tester);
    expect(question, findsNothing);
    check(sent).isEmpty();
  });

  testWidgets("a web page's address has no way to ask", (tester) async {
    final page = await open(tester, source: 'https://tides.example/board');
    check(page.handlers).not((it) => it.containsKey('conduitEmbedAsk'));
    check(page.document).not((it) => it.contains('input:prompt'));
  });
}
