import 'dart:async';
import 'dart:convert';

import 'package:conduit/features/chat/providers/text_to_speech_provider.dart';
import 'package:conduit/features/chat/widgets/assistant_message_widget.dart';
import 'package:conduit/features/chat/widgets/visualization_tool_call.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/shared/widgets/web_embed_scope.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/assistant_detail_header.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/held_web_view.dart';
import 'package:conduit/shared/widgets/markdown/renderer/details_block_widget.dart';
import 'package:conduit_core/features/web_embed/web_embed_document.dart';
import 'package:conduit_core/features/web_embed/web_embed_touches.dart'
    show kWebEmbedTouchesHandler, webEmbedTouchesScript;
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_core/services/structured_output.dart';
import 'package:conduit_core/services/structured_output_renderer.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart'
    show HorizontalDragGestureRecognizer, OneSequenceGestureRecognizer;
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../../support/web_view_features.dart';
import '../../../support/rule_waits.dart';

/// Plays the web view plugin: records each web view the view builds.
final class _WebViews extends InAppWebViewPlatform {
  final built = <PlatformInAppWebViewWidgetCreationParams>[];

  /// Whether the device's web view runs a script before the page's own.
  var scriptsFirst = true;
  Future<void>? answers;

  @override
  PlatformWebViewFeature createPlatformWebViewFeatureStatic() =>
      TestWebViewFeatures(scriptsFirst: scriptsFirst, answers: answers);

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
  Widget build(BuildContext context) => _Touched(params.gestureRecognizers!);

  @override
  T controllerFromPlatform<T>(PlatformInAppWebViewController controller) =>
      throw UnimplementedError();

  @override
  void dispose() {}
}

/// Has the web view's recognizers hear its fingers, the same ones for all.
final class _Touched extends StatefulWidget {
  const _Touched(this.recognizers);

  final Set<Factory<OneSequenceGestureRecognizer>> recognizers;

  @override
  State<_Touched> createState() => _TouchedState();
}

final class _TouchedState extends State<_Touched> {
  late final _drags = [
    for (final recognizer in widget.recognizers)
      // It takes no finger that nobody hears of.
      (recognizer.constructor() as HorizontalDragGestureRecognizer)
        ..onStart = (_) {},
  ];

  @override
  void dispose() {
    for (final drag in _drags) {
      drag.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: (event) {
      for (final drag in _drags) {
        drag.addPointer(event);
      }
    },
    child: const SizedBox.expand(),
  );
}

/// The page's side of a web view: the bridge handler the view registers,
/// and the messages it delivers.
final class _Page extends PlatformInAppWebViewController {
  _Page()
    : super.implementation(
        const PlatformInAppWebViewControllerCreationParams(id: 'chart'),
      );

  final handlers = <String, Function>{};
  final scripts = <String>[];

  /// What was delivered to the frame, decoded.
  List<Map<String, Object?>> get delivered => [
    for (final script in scripts)
      jsonDecode(
        jsonDecode(
          script.substring(script.indexOf('(') + 1, script.lastIndexOf(')')),
        ) as String,
      ) as Map<String, Object?>,
  ];

  @override
  void addJavaScriptHandler({
    required String handlerName,
    required Function callback,
  }) => handlers[handlerName] = callback;

  @override
  Future<dynamic> evaluateJavascript({
    required String source,
    ContentWorld? contentWorld,
  }) async {
    scripts.add(source);
    return null;
  }
}

/// A frame the view opened, answering as the frame's runtime would.
final class _Frame {
  _Frame(this.view) {
    view.onWebViewCreated!(InAppWebViewController.fromPlatform(platform: page));
  }

  final PlatformInAppWebViewWidgetCreationParams view;
  final page = _Page();

  Uri get url => view.initialData!.baseUrl!.uriValue;

  Object? post(Map<String, Object?> message, {String? token, String? origin}) {
    final html = view.initialData!.data;
    final bridgeToken = RegExp(r'const token = "([0-9a-f]+)"')
        .firstMatch(html)!
        .group(1);
    final handler =
        page.handlers.entries
                .singleWhere((entry) => entry.key != kWebEmbedTouchesHandler)
                .value
            as dynamic Function(JavaScriptHandlerFunctionData);
    return handler(
      JavaScriptHandlerFunctionData(
        args: [token ?? bridgeToken, jsonEncode(message)],
        isMainFrame: true,
        origin: WebUri(origin ?? url.origin),
        requestUrl: WebUri(url.toString()),
      ),
    );
  }
}

_WebViews _installWebViews() {
  final previous = InAppWebViewPlatform.instance;
  final webViews = _WebViews();
  InAppWebViewPlatform.instance = webViews;
  addTearDown(() {
    if (previous != null) InAppWebViewPlatform.instance = previous;
  });
  return webViews;
}

String _arguments(String html, {bool chartjs = false}) => jsonEncode({
  'title': 'Tide heights',
  'html': html,
  if (chartjs) 'libraries': ['chartjs'],
});

const _accepted =
    '[{"type":"input_text","text":"{\\"status\\": \\"accepted\\"}"}]';

class _InactiveTts extends TextToSpeechController {
  @override
  TextToSpeechState build() => const TextToSpeechState();
}

class _NoMessages extends ChatMessagesNotifier {
  @override
  List<ChatMessage> build() => const <ChatMessage>[];
}

class _Active extends ActiveConversationNotifier {
  _Active(this._chat);

  final Conversation? _chat;

  @override
  Conversation? build() => _chat;
}

final _said = NotifierProvider<_Said, String?>(_Said.new);

class _Said extends Notifier<String?> {
  @override
  String? build() => '';
  void set(String? rule) => state = rule;
}

Widget _harness({
  Widget? child,
  GoRouter? router,
  required List<String> fetched,
  bool Function()? serverHasLibraries,
  Conversation? chat,
  RuleWaits? waits,
}) => ProviderScope(
  overrides: [
    visualizationLibrariesProvider.overrideWithValue(
      VisualizationLibraries((path) async {
        fetched.add(path);
        if (serverHasLibraries?.call() == false) {
          return '<!doctype html><title>Not found</title>';
        }
        return '/* $path */';
      }),
    ),
    webEmbedServerRuleWaitProvider.overrideWithValue(waits ?? RuleWaits()),
    if (chat != null)
      activeConversationProvider.overrideWith(() => _Active(chat)),
  ],
  child: router == null
      ? MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: child),
        )
      : MaterialApp.router(
          key: ObjectKey(router),
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          routerConfig: router,
        ),
);

Widget _visualization({
  required String arguments,
  String result = '',
  String resultStatus = 'completed',
  String? status = 'in_progress',
}) => VisualizationToolCall(
  arguments: arguments,
  result: result,
  resultStatus: resultStatus,
  status: status,
  callDone: result.isNotEmpty,
  heightKey: 'message|call',
  toolRow: (_) => const Text('tool row'),
);

void main() {
  group('a visualization\'s web view', () {
    testWidgets('exists only while it is on screen or nearly', (tester) async {
      final webViews = _installWebViews();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final fetched = <String>[];
      await tester.pumpWidget(
        _harness(
          fetched: fetched,
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                const SizedBox(height: 3000),
                _visualization(
                  arguments: _arguments('<svg><rect width="4"/></svg>'),
                  result: _accepted,
                  status: 'completed',
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(webViews.built, isEmpty);
      expect(fetched, isEmpty);

      controller.jumpTo(2900);
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(find.byType(InAppWebView), findsOneWidget);
      double frameHeight() => tester
          .getSize(find.byKey(const ValueKey('visualization-frame')))
          .height;
      _Frame(webViews.built.single).post({'type': 'height', 'value': 320});
      await tester.pump();
      expect(frameHeight(), 320);

      controller.jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(find.byType(InAppWebView), findsNothing);
      expect(frameHeight(), 320);
    });

    testWidgets('is as high as its drawing, and one cut short scrolls inside '
        'it', (tester) async {
      final webViews = _installWebViews();
      final chat = ScrollController();
      addTearDown(chat.dispose);
      await tester.pumpWidget(
        _harness(
          fetched: [],
          child: SingleChildScrollView(
            controller: chat,
            child: Column(
              children: [
                _visualization(
                  arguments: _arguments('<svg><rect width="4"/></svg>'),
                  result: _accepted,
                  status: 'completed',
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump();
      }
      final frame = _Frame(webViews.built.single);
      final drawing = find.byKey(const ValueKey('visualization-frame'));
      // A little over the limit, it is shown whole.
      for (final (says, shown) in [
        (2400, 2400.0),
        (3000, 3000.0),
        (3001, 2400.0),
      ]) {
        frame.post({'type': 'height', 'value': says});
        await tester.pump();
        expect(tester.getSize(drawing).height, shown, reason: '$says');
      }

      Future<double> swipedUp() async {
        chat.jumpTo(100);
        await tester.pump();
        await tester.dragFrom(const Offset(400, 300), const Offset(0, -200));
        await tester.pumpAndSettle();
        return chat.offset;
      }

      final tell =
          frame.page.handlers[kWebEmbedTouchesHandler]!
              as dynamic Function(List<dynamic>);
      // More below: the swipe is the drawing's. At its end, the chat's.
      tell([
        [
          [0, 0, 800, 2400, 2],
        ],
      ]);
      expect(await swipedUp(), 100);
      tell([
        [
          [0, 0, 800, 2400, 1],
        ],
      ]);
      expect(await swipedUp(), greaterThan(200));
      // Two fingers are the drawing's.
      chat.jumpTo(100);
      await tester.pump();
      final fingers = [
        for (final x in [300.0, 500.0])
          await tester.startGesture(Offset(x, 300)),
      ];
      for (final finger in fingers) {
        await finger.moveBy(const Offset(0, -200));
        await finger.up();
      }
      await tester.pumpAndSettle();
      expect(chat.offset, 100);
      // Its height is remembered for its place in the message.
      frame.post({'type': 'height', 'value': 160});
    });

    testWidgets('is held to no host, and has no WebRTC in any frame; the next '
        'one waits until its page loads', (tester) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      try {
        final webViews = _installWebViews();
        await tester.pumpWidget(
          _harness(
            fetched: [],
            child: ListView(
              children: [
                for (final width in [4, 5])
                  _visualization(
                    arguments: _arguments('<svg><rect width="$width"/></svg>'),
                    result: _accepted,
                    status: 'completed',
                  ),
              ],
            ),
          ),
        );
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        final view = webViews.built.last;
        expect(
          view.initialSettings!.contentBlockers!.map((rule) => rule.toMap()),
          webViewHostRules(),
        );
        expect(view.initialData, isNotNull);
        for (final part in [
          webEmbedBlockedNetworkScript,
          // Which tells of its parts that have a use for a finger.
          webEmbedTouchesScript,
        ]) {
          expect(
            view.initialUserScripts!
                .singleWhere((script) => script.source.contains(part))
                .forMainFrameOnly,
            isFalse,
          );
        }

        expect(find.byType(InAppWebView), findsOneWidget);
        void startLoading() {
          final frame = _Frame(webViews.built.last);
          frame.view.onLoadStart!(
            InAppWebViewController.fromPlatform(platform: frame.page),
            WebUri('${frame.url}'),
          );
        }

        startLoading();
        await tester.pump();
        expect(find.byType(InAppWebView), findsNWidgets(2));
        startLoading();
        await tester.pumpWidget(const SizedBox());
      } finally {
        debugDefaultTargetPlatformOverride = null;
      }
    });

    testWidgets("draws only once the server's rule is known, and under it", (
      tester,
    ) async {
      final webViews = _installWebViews();
      final waits = RuleWaits();
      Future<void> under(String? rule) async {
        await tester.pumpWidget(
          _harness(
            fetched: [],
            waits: waits,
            child: ProviderScope(
              key: ValueKey(rule),
              overrides: [
                webEmbedServerRuleProvider.overrideWith((ref) => rule),
                activeServerProvider.overrideWithValue(
                  const AsyncData(
                    ServerConfig(
                      id: 'harbour',
                      name: 'Harbour',
                      url: 'https://chat.example.test',
                    ),
                  ),
                ),
              ],
              child: WebEmbedServerScope(
                playsMedia: true,
                underRule: true,
                server: 'harbour',
                child: _visualization(
                  arguments: _arguments('<svg><rect width="4"/></svg>'),
                  result: _accepted,
                  status: 'completed',
                ),
              ),
            ),
          ),
        );
        for (var frame = 0; frame < 4; frame++) {
          await tester.pump();
        }
      }

      waits.unanswered = false;
      await under(null);
      expect(webViews.built, isEmpty);
      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(find.text(l10n.visualizationPreparing), findsOneWidget);
      expect(find.text(l10n.weCouldntReachServer), findsNothing);
      expect(find.text('tool row'), findsNothing);
      waits.unanswered = true;
      await tester.pump();
      await tester.pump();
      expect(find.text(l10n.visualizationPreparing), findsNothing);
      expect(waits.pages, greaterThan(0));
      expect(find.text(l10n.weCouldntReachServer), findsOneWidget);
      expect(find.text('tool row'), findsOneWidget);
      await under("img-src 'none'");
      expect(waits.pages, 0);
      expect(
        tester
            .widget<InAppWebView>(find.byType(InAppWebView))
            .platform
            .params
            .initialData!
            .data,
        contains('img-src &amp;#39;none&amp;#39;'),
      );
    });

    for (final next in ["img-src 'none'", null]) {
      testWidgets('a rule that ${next == null ? 'is gone' : 'changes'} while it '
          'is opened holds for it', (tester) async {
        final webViews = _installWebViews();
        final purifier = Completer<String>();
        await tester.pumpWidget(
          _harness(
            fetched: [],
            child: ProviderScope(
              overrides: [
                visualizationLibrariesProvider.overrideWithValue(
                  VisualizationLibraries((_) => purifier.future),
                ),
                webEmbedServerRuleProvider.overrideWith(
                  (ref) => ref.watch(_said),
                ),
                activeServerProvider.overrideWithValue(
                  const AsyncData(
                    ServerConfig(
                      id: 'harbour',
                      name: 'Harbour',
                      url: 'https://chat.example.test',
                    ),
                  ),
                ),
              ],
              child: WebEmbedServerScope(
                playsMedia: true,
                underRule: true,
                server: 'harbour',
                child: _visualization(
                  arguments: _arguments('<svg><rect width="4"/></svg>'),
                  result: _accepted,
                  status: 'completed',
                ),
              ),
            ),
          ),
        );
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump();
        }
        final scope = ProviderScope.containerOf(
          tester.element(find.byType(VisualizationToolCall)),
        );
        scope.read(_said.notifier).set(next);
        await tester.pump();
        purifier.complete('/* purifier */');
        for (var frame = 0; frame < 5; frame++) {
          await tester.pump();
        }
        if (next == null) {
          expect(webViews.built, isEmpty);
          return;
        }
        expect(
          tester
              .widget<InAppWebView>(find.byType(InAppWebView))
              .platform
              .params
              .initialData!
              .data,
          contains('img-src &amp;#39;none&amp;#39;'),
        );
      });
    }

    testWidgets('is not made once the chart is gone', (tester) async {
      final answers = Completer<void>();
      final webViews = _installWebViews()..answers = answers.future;
      final fetched = <String>[];
      await tester.pumpWidget(
        _harness(
          fetched: fetched,
          child: _visualization(
            arguments: _arguments('<svg><rect width="4"/></svg>'),
            result: _accepted,
            status: 'completed',
          ),
        ),
      );
      await tester.pump();
      await tester.pumpWidget(const SizedBox());
      answers.complete();
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(fetched, isEmpty);
      expect(webViews.built, isEmpty);
    });

    testWidgets('is not made where its scripts may run first, and the row says '
        'why', (tester) async {
      final webViews = _installWebViews()..scriptsFirst = false;
      await tester.pumpWidget(
        _harness(
          fetched: [],
          child: _visualization(
            arguments: _arguments('<svg><rect width="4"/></svg>'),
            result: _accepted,
            status: 'completed',
          ),
        ),
      );
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(webViews.built, isEmpty);
      expect(find.text('tool row'), findsOneWidget);
      expect(find.textContaining('web view is too old'), findsOneWidget);
    });

    testWidgets('follows content above it that grows or shrinks, with no '
        'scroll', (tester) async {
      _installWebViews();
      final above = ValueNotifier<double>(3000);
      addTearDown(above.dispose);
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          child: SingleChildScrollView(
            child: Column(
              children: [
                ValueListenableBuilder<double>(
                  valueListenable: above,
                  builder: (_, height, _) => SizedBox(height: height),
                ),
                _visualization(
                  arguments: _arguments('<svg><rect width="4"/></svg>'),
                  result: _accepted,
                  status: 'completed',
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump();
        }
      }

      await settle();
      expect(find.byType(InAppWebView), findsNothing);

      above.value = 0;
      await settle();
      expect(find.byType(InAppWebView), findsOneWidget);

      above.value = 3000;
      await settle();
      expect(find.byType(InAppWebView), findsNothing);
    });

    testWidgets('runs an accepted visualization once, with the server\'s '
        'Chart.js and the appearance it has by then', (tester) async {
      final webViews = _installWebViews();
      final fetched = <String>[];
      final reduceMotion = ValueNotifier(false);
      addTearDown(reduceMotion.dispose);
      await tester.pumpWidget(
        _harness(
          fetched: fetched,
          child: ValueListenableBuilder<bool>(
            valueListenable: reduceMotion,
            builder: (context, value, _) => MediaQuery(
              data: MediaQuery.of(context).copyWith(disableAnimations: value),
              child: _visualization(
                arguments: _arguments('<canvas></canvas>', chartjs: true),
                result: _accepted,
                status: 'completed',
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final frame = _Frame(webViews.built.single);

      expect(frame.post({'type': 'connected'}), isTrue);
      expect(frame.page.delivered.single['type'], 'init');
      expect(
        frame.page.delivered.single['purifierSource'],
        '/* /visualizations/purify.min.js */',
      );

      reduceMotion.value = true;
      await tester.pump();
      frame.post({'type': 'ready'});
      await tester.pump();
      frame.post({'type': 'ready'});
      await tester.pump();
      expect(frame.page.delivered.map((message) => message['type']), [
        'init',
        'context',
        'finalize',
      ]);
      expect(
        (frame.page.delivered[1]['context']! as Map)['reducedMotion'],
        isTrue,
      );
      final finalized = frame.page.delivered
          .where((message) => message['type'] == 'finalize')
          .toList();
      expect(finalized, hasLength(1));
      expect(finalized.single['html'], '<canvas></canvas>');
      expect(
        finalized.single['chartSource'],
        '/* /visualizations/chart.umd.min.js */',
      );
      expect(fetched, [
        '/visualizations/purify.min.js',
        '/visualizations/chart.umd.min.js',
      ]);
      expect(
        frame.page.delivered.where((message) => message['type'] == 'preview'),
        isEmpty,
      );
    });

    testWidgets('goes nowhere once it is there', (tester) async {
      final webViews = _installWebViews();
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          child: _visualization(
            arguments: _arguments('<p>High</p>'),
            result: _accepted,
            status: 'completed',
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final frame = _Frame(webViews.built.single);
      for (final (url, policy) in [
        ('https://example.com/', NavigationActionPolicy.CANCEL),
        ('about:srcdoc', NavigationActionPolicy.ALLOW),
        ('about:srcdoc', NavigationActionPolicy.CANCEL),
        ('about:blank', NavigationActionPolicy.CANCEL),
      ]) {
        final answer = await frame.view.shouldOverrideUrlLoading!(
          InAppWebViewController.fromPlatform(platform: frame.page),
          NavigationAction(
            request: URLRequest(url: WebUri(url)),
            isForMainFrame: false,
          ),
        );
        expect(answer, policy, reason: url);
      }
    });

    testWidgets('redraws a streaming preview at most every interval', (
      tester,
    ) async {
      final webViews = _installWebViews();
      final arguments = ValueNotifier(_arguments('<p>a'));
      addTearDown(arguments.dispose);
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          child: ValueListenableBuilder<String>(
            valueListenable: arguments,
            builder: (_, value, _) => _visualization(arguments: value),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      final frame = _Frame(webViews.built.single);
      frame.post({'type': 'connected'});
      frame.post({'type': 'ready'});

      for (final html in ['<p>ab</p>', '<p>abc</p><p', '<p>abc</p><p>d</p>']) {
        final partial = _arguments(html);
        arguments.value = partial.substring(0, partial.length - 2);
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(kVisualizationPreviewInterval);
      final previews = frame.page.delivered
          .where((message) => message['type'] == 'preview')
          .map((message) => message['html'])
          .toList();
      expect(previews, ['<p>abc</p><p>d</p>']);
    });

    testWidgets('a message from anywhere but the page is refused', (
      tester,
    ) async {
      final webViews = _installWebViews();
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          child: _visualization(arguments: _arguments('<p>a</p>')),
        ),
      );
      await tester.pump();
      await tester.pump();
      final frame = _Frame(webViews.built.single);
      expect(frame.post({'type': 'connected'}, token: 'f00d'), isFalse);
      expect(
        frame.post({'type': 'connected'}, origin: 'https://example.com'),
        isFalse,
      );
      expect(frame.post({'type': 'navigate', 'url': 'https://x'}), isFalse);
      expect(frame.page.delivered, isEmpty);
    });

    testWidgets('a server without the libraries keeps the tool row, and is '
        'asked again when the chart comes back on screen', (tester) async {
      final webViews = _installWebViews();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final fetched = <String>[];
      var serverHasLibraries = false;
      await tester.pumpWidget(
        _harness(
          fetched: fetched,
          serverHasLibraries: () => serverHasLibraries,
          child: SingleChildScrollView(
            controller: controller,
            child: Column(
              children: [
                _visualization(
                  arguments: _arguments('<p>a</p>'),
                  result: _accepted,
                  status: 'completed',
                ),
                const SizedBox(height: 3000),
              ],
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump();
        }
      }

      Future<void> leaveAndComeBack() async {
        controller.jumpTo(2000);
        await settle();
        controller.jumpTo(0);
        await settle();
      }

      await settle();
      expect(webViews.built, isEmpty);
      expect(find.text('tool row'), findsOneWidget);

      await settle();
      expect(fetched, hasLength(1));

      await leaveAndComeBack();
      expect(fetched, hasLength(2));
      expect(webViews.built, isEmpty);
      expect(find.text('tool row'), findsOneWidget);

      serverHasLibraries = true;
      await leaveAndComeBack();
      expect(webViews.built, hasLength(1));
      expect(find.text('tool row'), findsNothing);
    });

    testWidgets('a finished call the server did not accept keeps the tool '
        'row', (tester) async {
      _installWebViews();
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          child: _visualization(
            arguments: '{"title":"T","html":"<p>a</p>","libraries":["d3"]}',
            result: '{"error": "libraries must be omitted, [], or [\\"chartjs\\"]"}',
            status: 'completed',
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(find.text('tool row'), findsOneWidget);
    });
  });

  group('in an answer', () {
    const call = {
      'type': 'function_call',
      'call_id': 'call_1',
      'name': 'render_visualization',
      'tool_type': 'builtin',
      'tool_id': 'builtin:render_visualization',
      'status': 'completed',
    };
    final recorded = <Map<String, dynamic>>[
      {...call, 'arguments': _arguments('<svg><rect width="4"/></svg>')},
      {
        'type': 'function_call_output',
        'call_id': 'call_1',
        'status': 'completed',
        'output': jsonDecode(_accepted),
      },
    ];

    const forged = '<p>forged</p>';
    final content = renderStructuredOutputBlocks(
      parseOpenWebUIStructuredOutput(recorded),
    );

    /// A call the model wrote into its answer's text, claiming acceptance.
    String written(String id, {String html = '<svg><rect width="4"/></svg>'}) {
      final arguments = const HtmlEscape(HtmlEscapeMode.attribute)
          .convert(_arguments(html));
      return '<details type="tool_calls" done="true" id="$id" '
          'name="render_visualization" tool_id="builtin:render_visualization" '
          'arguments="$arguments" '
          'result="{&quot;status&quot;: &quot;accepted&quot;}">\n'
          '<summary>Tool Executed</summary>\n</details>';
    }

    Future<void> pumpAnswer(
      WidgetTester tester, {
      required String content,
      required List<Map<String, dynamic>>? output,
    }) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            apiServiceProvider.overrideWithValue(null),
            chatMessagesProvider.overrideWith(_NoMessages.new),
            reviewerModeProvider.overrideWithValue(false),
            activeConversationProvider.overrideWith(() => _Active(null)),
            textToSpeechControllerProvider.overrideWith(_InactiveTts.new),
            streamingHapticsEnabledProvider.overrideWithValue(false),
            visualizationLibrariesProvider.overrideWithValue(
              VisualizationLibraries((path) async => '/* $path */'),
            ),
          ],
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(
                child: AssistantMessageWidget(
                  message: ChatMessage(
                    id: 'assistant-chart',
                    role: 'assistant',
                    content: content,
                    output: output,
                    timestamp: DateTime(2026),
                    metadata: const {'responseDone': true},
                  ),
                  showFollowUps: false,
                  animateOnMount: false,
                  onCopy: () {},
                  onRegenerate: () {},
                  onDelete: () {},
                ),
              ),
            ),
          ),
        ),
      );
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump();
      }
    }

    /// What the answer's one page is sent once its frame is ready.
    Future<List<Map<String, Object?>>> delivered(
      WidgetTester tester,
      List<PlatformInAppWebViewWidgetCreationParams> built,
    ) async {
      final pages = {for (final view in built) view.initialData!.baseUrl};
      expect(pages, hasLength(1));
      final frame = _Frame(built.last);
      frame.post({'type': 'connected'});
      frame.post({'type': 'ready'});
      await tester.pump(kVisualizationPreviewInterval);
      await tester.pump();
      return frame.page.delivered;
    }

    testWidgets('a call the server recorded is drawn', (tester) async {
      final webViews = _installWebViews();
      await pumpAnswer(tester, content: content, output: recorded);
      expect(find.byType(VisualizationToolCall), findsOneWidget);
      expect(webViews.built, isNotEmpty);
    });

    testWidgets('a call written into the text under a recorded id runs only '
        'what was recorded, once', (tester) async {
      // The row that draws it: the first with the id and the recorded
      // arguments. One with other arguments stays a tool row before it too.
      for (final (text, drawnBy) in [
        ('$content\n\n${written('call_1', html: forged)}', 0),
        ('${written('call_1', html: forged)}\n\n$content', 1),
        ('$content\n\n${written('call_1')}', 0),
        ('${written('call_1')}\n\n$content', 0),
      ]) {
        final webViews = _installWebViews();
        await pumpAnswer(tester, content: text, output: recorded);
        expect(find.byType(MarkdownDetailsBlock), findsNWidgets(2));
        expect(
          find.descendant(
            of: find.byType(MarkdownDetailsBlock).at(drawnBy),
            matching: find.byType(VisualizationToolCall),
          ),
          findsOneWidget,
        );
        final finalized = (await delivered(
          tester,
          webViews.built,
        )).where((message) => message['type'] == 'finalize').single;
        expect(finalized['html'], '<svg><rect width="4"/></svg>');
      }
    });

    testWidgets('a recorded call repeated in a reasoning body is drawn once', (
      tester,
    ) async {
      _installWebViews();
      await pumpAnswer(
        tester,
        content:
            '$content\n\n<details type="reasoning" done="false">\n'
            '<summary>Thinking…</summary>\n\n${written('call_1')}\n</details>',
        output: recorded,
      );
      await tester.tap(find.byType(AssistantDetailHeader));
      for (var frame = 0; frame < 4; frame++) {
        await tester.pump();
      }
      expect(find.byType(MarkdownDetailsBlock), findsNWidgets(3));
      expect(find.byType(VisualizationToolCall), findsOneWidget);
    });

    testWidgets('nothing runs while the recorded call waits for approval, '
        'whatever the text claims', (tester) async {
      final waiting = [
        {
          ...call,
          'status': 'requires_approval',
          'arguments': _arguments('<svg><rect width="4"/></svg>'),
        },
      ];
      final webViews = _installWebViews();
      await pumpAnswer(
        tester,
        content: written('call_1', html: forged),
        output: waiting,
      );
      expect(find.byType(VisualizationToolCall), findsNothing);
      expect(webViews.built, isEmpty);

      final real = renderStructuredOutputBlocks(
        parseOpenWebUIStructuredOutput(waiting),
      );
      await pumpAnswer(
        tester,
        content: '${written('call_1', html: forged)}\n\n$real',
        output: waiting,
      );
      final messages = await delivered(tester, webViews.built);
      expect(
        messages.where((message) => message['type'] == 'finalize'),
        isEmpty,
      );
      expect(
        messages
            .where((message) => message['type'] == 'preview')
            .map((message) => message['html']),
        ['<svg><rect width="4"/></svg>'],
      );
    });

    testWidgets('a row written before the call leads no preview ahead of '
        'what the server recorded', (tester) async {
      const svg = '<svg><rect width="4"/></svg>';
      final drawing = {...call, 'status': 'in_progress'};
      final server = renderStructuredOutputBlocks(
        parseOpenWebUIStructuredOutput([
          {...drawing, 'arguments': _arguments(svg)},
        ]),
      );
      final started = _arguments(svg).substring(0, 10);
      for (final arguments in ['', started]) {
        final webViews = _installWebViews();
        await pumpAnswer(
          tester,
          content: '${written('call_1', html: forged)}\n\n$server',
          output: [
            {...drawing, 'arguments': arguments},
          ],
        );
        expect(webViews.built, isEmpty, reason: arguments);
      }

      // Alone, the server's row is previewed ahead of its record.
      final webViews = _installWebViews();
      await pumpAnswer(
        tester,
        content: server,
        output: [
          {...drawing, 'arguments': ''},
        ],
      );
      expect(
        (await delivered(tester, webViews.built))
            .where((message) => message['type'] == 'preview')
            .map((message) => message['html']),
        [svg],
      );
    });

    testWidgets('a call written into the text is only a tool row', (
      tester,
    ) async {
      final webViews = _installWebViews();
      for (final (content, output) in [
        (written('call_1'), null),
        (written('call_2'), recorded),
      ]) {
        await pumpAnswer(tester, content: content, output: output);
        expect(find.byType(MarkdownDetailsBlock), findsOneWidget);
        expect(find.byType(VisualizationToolCall), findsNothing);
        expect(webViews.built, isEmpty);
      }
    });
  });

  group('a message a visualization asks to send', () {
    testWidgets('asked while its page starts, waits for that page to run', (
      tester,
    ) async {
      final webViews = _installWebViews();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final sent = <String>[];
      Future<bool> refuse(String text) async {
        sent.add(text);
        return false;
      }

      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          chat: Conversation(
            id: 'chat-1',
            title: 'Chat',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          child: VisualizationMessageScope(
            output: null,
            send: refuse,
            child: SingleChildScrollView(
              controller: controller,
              child: Column(
                children: [
                  _visualization(
                    arguments: _arguments('<button>June</button>'),
                    result: _accepted,
                    status: 'completed',
                  ),
                  const SizedBox(height: 3000),
                ],
              ),
            ),
          ),
        ),
      );
      Future<void> settle() async {
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump();
        }
      }

      /// A page whose accepted script asks to send as it starts.
      Future<_Frame> start() async {
        await settle();
        final frame = _Frame(webViews.built.last);
        frame.post({'type': 'connected'});
        frame.post({'type': 'ready'});
        frame.post({
          'type': 'send-message',
          'requestId': '1',
          'text': 'Show June',
        });
        await settle();
        return frame;
      }

      Iterable<Object?> answers(_Frame frame) => frame.page.delivered
          .where((message) => message['type'] == 'send-message-result')
          .map((message) => message['sent']);
      final send = find.text('Send');

      var frame = await start();
      expect(send, findsNothing);
      expect(answers(frame), isEmpty);
      frame.post({'type': 'initialized'});
      await tester.pumpAndSettle();
      await tester.tap(send);
      await tester.pumpAndSettle();
      expect(sent, ['Show June']);
      expect(answers(frame), [false]);

      controller.jumpTo(2000);
      await settle();
      controller.jumpTo(0);
      frame = await start();
      expect({
        for (final view in webViews.built) view.initialData!.baseUrl,
      }, hasLength(2));
      expect(send, findsNothing);
      expect(answers(frame), isEmpty);
      frame.post({'type': 'initialized'});
      await tester.pumpAndSettle();
      expect(send, findsOneWidget);
    });

    testWidgets('declined once, it asks no more, even from a new page', (
      tester,
    ) async {
      final webViews = _installWebViews();
      final controller = ScrollController();
      addTearDown(controller.dispose);
      final sent = <String>[];
      Future<bool> take(String text) async {
        sent.add(text);
        return true;
      }

      Future<void> show(String html) => tester.pumpWidget(
        _harness(
          fetched: <String>[],
          chat: Conversation(
            id: 'chat-1',
            title: 'Chat',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
          child: VisualizationMessageScope(
            output: null,
            send: take,
            child: SingleChildScrollView(
              controller: controller,
              child: Column(
                children: [
                  _visualization(
                    arguments: _arguments(html),
                    result: _accepted,
                    status: 'completed',
                  ),
                  const SizedBox(height: 3000),
                ],
              ),
            ),
          ),
        ),
      );
      await show('<button>June</button>');
      Future<void> settle() async {
        for (var frame = 0; frame < 3; frame++) {
          await tester.pump();
        }
      }

      Future<_Frame> start() async {
        await settle();
        final frame = _Frame(webViews.built.last);
        frame.post({'type': 'connected'});
        frame.post({'type': 'ready'});
        frame.post({'type': 'initialized'});
        await settle();
        return frame;
      }

      Future<void> ask(_Frame frame, String id) async {
        frame.post({'type': 'send-message', 'requestId': id, 'text': 'Again'});
        await tester.pumpAndSettle();
      }

      Iterable<Object?> answers(_Frame frame) => frame.page.delivered
          .where((message) => message['type'] == 'send-message-result')
          .map((message) => message['sent']);

      var frame = await start();
      await ask(frame, '1');
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(answers(frame), [false]);

      await ask(frame, '2');
      expect(find.text('Send'), findsNothing);
      expect(answers(frame), [false, false]);

      controller.jumpTo(2000);
      await settle();
      controller.jumpTo(0);
      frame = await start();
      await ask(frame, '3');
      expect(find.text('Send'), findsNothing);
      expect(answers(frame), [false]);
      expect(sent, isEmpty);

      // Another version of the answer can have another chart in the same place.
      await show('<button>July</button>');
      frame = await start();
      await ask(frame, '4');
      expect(find.text('Send'), findsOneWidget);
    });

    for (final (way, leave) in [
      ('a link to another place', (GoRouter r, ValueNotifier<bool> _) => r.go('/other')),
      ('a sign-out', (GoRouter _, ValueNotifier<bool> out) => out.value = true),
      ('a navigator built anew', null),
    ])
      testWidgets('whose question goes with $way is not declined, and may ask '
          'again', (tester) async {
        final webViews = _installWebViews();
        final signedOut = ValueNotifier(false);
        addTearDown(signedOut.dispose);
        GoRouter router() {
          final router = GoRouter(
            initialLocation: '/chat',
            refreshListenable: signedOut,
            redirect: (_, _) => signedOut.value ? '/other' : null,
            routes: [
              GoRoute(
                path: '/chat',
                builder: (_, _) => Scaffold(
                  body: VisualizationMessageScope(
                    output: null,
                    send: (_) async => true,
                    child: SingleChildScrollView(
                      child: _visualization(
                        arguments: _arguments('<button>June</button>'),
                        result: _accepted,
                        status: 'completed',
                      ),
                    ),
                  ),
                ),
              ),
              GoRoute(path: '/other', builder: (_, _) => const Text('Other')),
            ],
          );
          addTearDown(router.dispose);
          return router;
        }

        Future<GoRouter> show(GoRouter router) async {
          await tester.pumpWidget(
            _harness(
              fetched: <String>[],
              chat: Conversation(
                id: 'chat-1',
                title: 'Chat',
                createdAt: DateTime(2026),
                updatedAt: DateTime(2026),
              ),
              router: router,
            ),
          );
          return router;
        }

        Future<void> ask() async {
          await tester.pump();
          // On the iPhone the page before still has its turn.
          await tester.pump(heldWebViewTurnLimit);
          for (var frame = 0; frame < 3; frame++) {
            await tester.pump();
          }
          final frame = _Frame(webViews.built.last);
          for (final message in [
            {'type': 'connected'},
            {'type': 'ready'},
            {'type': 'initialized'},
            {'type': 'send-message', 'requestId': '1', 'text': 'Show June'},
          ]) {
            frame.post(message);
          }
          await tester.pumpAndSettle();
        }

        final first = await show(router());
        await ask();
        expect(find.text('Send'), findsOneWidget);
        if (leave == null) {
          await show(router());
        } else {
          leave(first, signedOut);
          await tester.pumpAndSettle();
          expect(find.text('Send'), findsNothing);
          signedOut.value = false;
          first.go('/chat');
          await tester.pumpAndSettle();
        }
        await ask();
        expect(find.text('Send'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(heldWebViewTurnLimit);
      }, variant: TargetPlatformVariant.mobile());
  });
}
