import 'dart:convert';

import 'package:conduit/features/chat/widgets/visualization_tool_call.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:flutter_inappwebview/flutter_inappwebview.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

/// Plays the web view plugin: records each web view the view builds.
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
        page.handlers.values.single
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

Widget _harness({
  required Widget child,
  required List<String> fetched,
  bool serverHasLibraries = true,
}) => ProviderScope(
  overrides: [
    visualizationLibrariesProvider.overrideWithValue(
      VisualizationLibraries((path) async {
        fetched.add(path);
        if (!serverHasLibraries)
          return '<!doctype html><title>Not found</title>';
        return '/* $path */';
      }),
    ),
  ],
  child: MaterialApp(
    theme: AppTheme.light(TweakcnThemes.t3Chat),
    localizationsDelegates: conduitLocalizationsDelegates,
    supportedLocales: AppLocalizations.supportedLocales,
    home: Scaffold(body: child),
  ),
);

Widget _visualization({
  required String arguments,
  String result = '',
  String? status = 'in_progress',
}) => VisualizationToolCall(
  arguments: arguments,
  result: result,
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
      final frameHeight = tester
          .getSize(find.byKey(const ValueKey('visualization-frame')))
          .height;

      controller.jumpTo(0);
      await tester.pump();
      await tester.pump();
      expect(find.byType(InAppWebView), findsNothing);
      expect(
        tester
            .getSize(find.byKey(const ValueKey('visualization-frame')))
            .height,
        frameHeight,
      );
    });

    testWidgets('runs an accepted visualization once, with the server\'s '
        'Chart.js', (tester) async {
      final webViews = _installWebViews();
      final fetched = <String>[];
      await tester.pumpWidget(
        _harness(
          fetched: fetched,
          child: _visualization(
            arguments: _arguments('<canvas></canvas>', chartjs: true),
            result: _accepted,
            status: 'completed',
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

      frame.post({'type': 'ready'});
      await tester.pump();
      frame.post({'type': 'ready'});
      await tester.pump();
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

    testWidgets('a server without the libraries keeps the tool row', (
      tester,
    ) async {
      final webViews = _installWebViews();
      await tester.pumpWidget(
        _harness(
          fetched: <String>[],
          serverHasLibraries: false,
          child: _visualization(
            arguments: _arguments('<p>a</p>'),
            result: _accepted,
            status: 'completed',
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(webViews.built, isEmpty);
      expect(find.text('tool row'), findsOneWidget);
    });
  });

  group('a message a visualization asks to send', () {
    /// Whether it was sent, what was sent, and how often the user was asked.
    Future<String> ask({
      String? text = 'Show June',
      bool agree = true,
      String? chatAfter = 'chat-1',
      bool canSend = true,
    }) async {
      final sent = <String>[];
      var asked = 0;
      var chat = 'chat-1';
      final result = await sendVisualizationMessage(
        text: text,
        currentChat: () => chat,
        sender: () => canSend ? (text) async => sent.add(text) : null,
        confirm: (_) async {
          asked++;
          chat = chatAfter ?? chat;
          return agree;
        },
      );
      return '$result $sent asked $asked';
    }

    test('is sent once the user agrees', () async {
      expect(await ask(), 'true [Show June] asked 1');
    });

    test('is not sent when the user declines', () async {
      expect(await ask(agree: false), 'false [] asked 1');
    });

    test('is not sent into another chat opened meanwhile', () async {
      expect(await ask(chatAfter: 'chat-2'), 'false [] asked 1');
    });

    test('is refused without asking where no message may be sent', () async {
      expect(await ask(text: null), 'false [] asked 0');
      expect(await ask(canSend: false), 'false [] asked 0');
    });
  });
}
