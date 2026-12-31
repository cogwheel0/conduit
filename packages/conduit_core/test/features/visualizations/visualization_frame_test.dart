import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/features/web_embed/page_message.dart';
import 'package:conduit_core/features/web_embed/web_view_host_rules.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';
import '../../support/run_node.dart';

final _activeApiProvider = NotifierProvider<_ActiveApi, ApiService?>(
  _ActiveApi.new,
);

final class _ActiveApi extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  void set(ApiService? api) => state = api;
}

/// Answers every request with a script naming the address it was sent to.
final class _Scripts implements HttpClientAdapter {
  final List<String> asked = [];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    asked.add('${options.uri}');
    return ResponseBody.fromString('/* ${options.uri} */', 200);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  group('the pages', () {
    final page = visualizationHostPage(
      title: 'Tides "high" & <low>',
      bridge: '(payload) => {}',
      deliverName: '__deliver_1a2b',
    );
    final host = html.parse(page);
    final frameElement = host.getElementById('visualization-frame')!;
    final frame = html.parse(frameElement.attributes['srcdoc']);

    String? policy(dynamic document) => document
        .querySelector('meta[http-equiv="Content-Security-Policy"]')
        ?.attributes['content'];

    test('run the content in an opaque frame without network', () {
      expect(frameElement.attributes['sandbox'], 'allow-scripts');
      expect(frameElement.attributes['title'], 'Tides "high" & <low>');
      for (final directive in [
        "default-src 'none'",
        "connect-src 'none'",
        "frame-src 'none'",
        "form-action 'none'",
        "base-uri 'none'",
      ]) {
        expect(policy(frame), contains(directive));
      }
      expect(policy(frame), kVisualizationFramePolicy);
      for (final directive in [
        "default-src 'none'",
        "connect-src 'none'",
        "form-action 'none'",
      ]) {
        expect(policy(host), contains(directive));
      }
      ComposedPage(page).expectOnlyItsScripts(handlers: false);
      // Those the runtime makes of the content and the libraries too.
      expect(frame.outerHtml, contains("script.nonce = 'conduit';"));
    });

    test('tell why something failed, no more of it than fits', () {
      final script = ComposedPage(page).frame.split('<script nonce="conduit">');
      final said = runNode('''
const hears = {}, said = [];
const hear = (type, run) => (hears[type] ??= new Set()).add(run);
const window = {addEventListener: hear, removeEventListener() {}};
const parent = {postMessage() {}};
const document = {addEventListener() {}, getElementById: () => ({}),
  createElement: () => { throw new Error('No sanitizer here'); }};
class ResizeObserver { observe() {} }
new Function('window', 'document', 'parent', 'ResizeObserver',
  ${jsonEncode(script.last.split('</script>').first)})(
  window, document, parent, ResizeObserver);
const say = (type, event) => { for (const run of hears[type]) run(event); };
const port = {postMessage: (data) => said.push(data)};
say('message', {source: parent, data: {type: 'visualization:connect'}, ports: [port]});
port.onmessage({data: {type: 'init', purifierSource: ''}});
say('error', {message: 'tides is not defined'});
say('unhandledrejection', {reason: 'x'.repeat(${kVisualizationMaxErrorChars + 1})});
console.log(JSON.stringify(said));
''');
      if (said == null) return;
      expect(said, [
        for (final message in [
          'No sanitizer here',
          'tides is not defined',
          'x' * kVisualizationMaxErrorChars,
        ])
          {'type': 'error', 'message': message},
      ]);
    });

    test('are the ones the Mac tries in a real web view', () {
      Map<String, dynamic> fixture(String name) =>
          jsonDecode(File('test/fixtures/$name').readAsStringSync())
              as Map<String, dynamic>;
      final tried = fixture('visualizations/page.json');
      final names = fixture('mcp_apps/desktop_page.json');
      expect(
        tried['html'],
        visualizationHostPage(
          title: tried['title'] as String,
          bridge: names['bridge'] as String,
          deliverName: names['deliverName'] as String,
        ),
      );
      expect(tried['frameScripts'], names['frameScripts']);
      expect(jsonDecode(tried['contentRules'] as String), webViewHostRules());
    });

    test('name nothing to load from anywhere', () {
      for (final document in [page, frameElement.attributes['srcdoc']!]) {
        expect(document, isNot(contains('http://')));
        expect(document, isNot(contains('https://')));
        expect(document, isNot(contains('//cdn')));
      }
      for (final document in [host, frame]) {
        expect(document.querySelectorAll('[src]'), isEmpty);
        expect(document.querySelectorAll('link'), isEmpty);
      }
    });
  });

  group('the messages every UI shares', () {
    final cases = jsonDecode(
      File('test/fixtures/visualizations/messages.json').readAsStringSync(),
    ) as Map<String, dynamic>;
    Map<String, dynamic> filled(Object? object, Object? fill) => {
      ...object! as Map<String, dynamic>,
      if (fill case {
        'field': final String field,
        'text': final String text,
        'times': final int times,
      })
        field: text * times,
    };

    test('keep to the same limits', () {
      expect(cases['maxMessageLength'], kVisualizationMaxMessageChars);
      expect(cases['maxSendLength'], kPageMessageMaxChars);
      expect(cases['maxErrorLength'], kVisualizationMaxErrorChars);
    });

    for (final item in cases['fromPage'] as List) {
      final each = item as Map<String, dynamic>;
      test('from the page: ${each['name']}', () {
        final payload =
            each['payload'] as String? ??
            jsonEncode(filled(each['object'], each['fill']));
        final read = switch (VisualizationFrameMessage.parse(payload)) {
          null => null,
          VisualizationConnected() => {'type': 'connected'},
          VisualizationReady() => {'type': 'ready'},
          VisualizationInitialized() => {'type': 'initialized'},
          VisualizationHeight(:final value) => {
            'type': 'height',
            'value': value,
          },
          VisualizationError(:final message) => {
            'type': 'error',
            'message': message,
          },
          VisualizationSendMessage(:final requestId, :final text) => {
            'type': 'send-message',
            'requestId': requestId,
            'text': text,
          },
        };
        expect(
          read,
          each['message'] == null
              ? isNull
              : filled(each['message'], each['messageFill']),
        );
      });
    }

    VisualizationContext context(Object? from) {
      final it = from! as Map<String, dynamic>;
      final colors = it['colors'] as Map<String, dynamic>;
      int color(String name) => int.parse(colors[name] as String, radix: 16);
      return VisualizationContext(
        dark: it['dark'] as bool,
        language: it['language'] as String,
        rightToLeft: it['rightToLeft'] as bool,
        reducedMotion: it['reducedMotion'] as bool,
        textScale: (it['textScale'] as num).toDouble(),
        colors: VisualizationColors(
          background: color('background'),
          surface: color('surface'),
          text: color('text'),
          muted: color('muted'),
          border: color('border'),
          accent: color('accent'),
        ),
      );
    }

    for (final item in cases['toPage'] as List) {
      final each = item as Map<String, dynamic>;
      test('to the page: ${each['name']}', () {
        final make = each['make'] as Map<String, dynamic>;
        final made = switch (make['message']) {
          'init' => VisualizationHostMessage.init(
            purifierSource: make['purifier'] as String,
            context: context(make['context']),
          ),
          'context' => VisualizationHostMessage.context(
            context(make['context']),
          ),
          'preview' => VisualizationHostMessage.preview(make['html'] as String),
          'finalize' => VisualizationHostMessage.finalize(
            html: make['html'] as String,
            chartSource: make['chart'] as String?,
          ),
          'sendResult' => VisualizationHostMessage.sendResult(
            requestId: make['requestId'] as String,
            sent: make['sent'] as bool,
          ),
          final other => fail('no message $other'),
        };
        expect(jsonDecode(made), each['json']);
      });
    }
  });

  group('the libraries', () {
    test(
      'come from the server\'s own visualizations folder, once each',
      () async {
        final asked = <String>[];
        final libraries = VisualizationLibraries((path) async {
          asked.add(path);
          return '/*! $path */';
        });
        await Future.wait([
          libraries.load(VisualizationLibrary.purifier),
          libraries.load(VisualizationLibrary.purifier),
          libraries.load(VisualizationLibrary.chartjs),
        ]);
        await libraries.load(VisualizationLibrary.chartjs);
        expect(asked, [
          '/visualizations/purify.min.js',
          '/visualizations/chart.umd.min.js',
        ]);
      },
    );

    test('a page in place of a script is not one', () async {
      final libraries = VisualizationLibraries(
        (_) async => '\n<!doctype html><title>Open WebUI</title>',
      );
      await expectLater(
        libraries.load(VisualizationLibrary.chartjs),
        throwsA(isA<VisualizationLibraryUnavailable>()),
      );
    });

    test('a failed fetch is tried again next time', () async {
      var attempts = 0;
      final libraries = VisualizationLibraries((_) async {
        attempts++;
        if (attempts == 1) throw StateError('offline');
        return 'window.DOMPurify = {};';
      });
      await expectLater(
        libraries.load(VisualizationLibrary.purifier),
        throwsA(isA<VisualizationLibraryUnavailable>()),
      );
      expect(
        await libraries.load(VisualizationLibrary.purifier),
        'window.DOMPurify = {};',
      );
      expect(attempts, 2);
    });

    test('start again when the account\'s address changes', () async {
      final workers = WorkerManager();
      addTearDown(workers.dispose);
      final scripts = _Scripts();
      ApiService at(String url) {
        final api = ApiService(
          serverConfig: ServerConfig(id: 'server-1', name: 'Home', url: url),
          workerManager: workers,
          authToken: 'session-token',
        )..dio.httpClientAdapter = scripts;
        addTearDown(api.dispose);
        return api;
      }

      final container = ProviderContainer(
        overrides: [
          apiServiceProvider.overrideWith(
            (ref) => ref.watch(_activeApiProvider),
          ),
        ],
      );
      addTearDown(container.dispose);
      final active = container.read(_activeApiProvider.notifier);
      Future<String> purifier() => container
          .read(visualizationLibrariesProvider)
          .load(VisualizationLibrary.purifier);

      active.set(at('https://charts.example'));
      await purifier();
      active.set(at('https://charts.example'));
      await purifier();
      active.set(at('https://charts.example:8443'));
      expect(
        await purifier(),
        '/* https://charts.example:8443/visualizations/purify.min.js */',
      );
      expect(scripts.asked, [
        'https://charts.example/visualizations/purify.min.js',
        'https://charts.example:8443/visualizations/purify.min.js',
      ]);
    });

    test('without a server there are none', () async {
      await expectLater(
        VisualizationLibraries(null).load(VisualizationLibrary.purifier),
        throwsA(isA<VisualizationLibraryUnavailable>()),
      );
    });
  });
}
