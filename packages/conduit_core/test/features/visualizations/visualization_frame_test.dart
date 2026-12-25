import 'dart:convert';
import 'dart:typed_data';

import 'package:conduit_core/features/visualizations/visualization_frame.dart';
import 'package:conduit_core/features/visualizations/visualization_libraries.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/composed_page.dart';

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
        "script-src-attr 'none'",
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
    });

    test('let only their own script elements run', () {
      ComposedPage(page).expectOnlyItsScripts(handlers: false);
      // Those the runtime makes of the content and the libraries too.
      expect(frame.outerHtml, contains("script.nonce = 'conduit';"));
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

  group('a message from the frame', () {
    final long = 'x' * 600;
    final cases = <(String, VisualizationFrameMessage?)>[
      ('{"type":"connected"}', const VisualizationConnected()),
      ('{"type":"ready"}', const VisualizationReady()),
      ('{"type":"initialized"}', const VisualizationInitialized()),
      ('{"type":"height","value":312}', const VisualizationHeight(312)),
      ('{"type":"height","value":0}', const VisualizationHeight(0)),
      ('{"type":"height","value":-1}', null),
      ('{"type":"height","value":"312"}', null),
      ('{"type":"height"}', null),
      (
        '{"type":"error","message":"Chart is not defined"}',
        const VisualizationError('Chart is not defined'),
      ),
      (
        jsonEncode({'type': 'error', 'message': long}),
        VisualizationError('x' * 500),
      ),
      ('{"type":"error","message":{"stack":"x"}}', null),
      (
        '{"type":"send-message","requestId":"1","text":"Show June"}',
        const VisualizationSendMessage(requestId: '1', text: 'Show June'),
      ),
      (
        '{"type":"send-message","requestId":"2","text":"   "}',
        const VisualizationSendMessage(requestId: '2', text: null),
      ),
      (
        jsonEncode({
          'type': 'send-message',
          'requestId': '3',
          'text': 'y' * (kVisualizationMaxSendMessageChars + 1),
        }),
        const VisualizationSendMessage(requestId: '3', text: null),
      ),
      (
        '{"type":"send-message","requestId":"4","text":7}',
        const VisualizationSendMessage(requestId: '4', text: null),
      ),
      (
        jsonEncode({
          'type': 'send-message',
          'requestId': 'r' * 81,
          'text': 'a',
        }),
        null,
      ),
      ('{"type":"send-message","requestId":5,"text":"a"}', null),
      ('{"type":"navigate","url":"https://example.com"}', null),
      ('{"type":"init"}', null),
      ('["height", 3]', null),
      ('not json', null),
      ('', null),
      (
        jsonEncode({
          'type': 'error',
          'message': 'z' * kVisualizationMaxMessageChars,
        }),
        null,
      ),
    ];
    for (final (payload, expected) in cases) {
      test(payload.length > 60 ? '${payload.substring(0, 60)}…' : payload, () {
        expect(VisualizationFrameMessage.parse(payload), expected);
      });
    }
  });

  group('a message to the frame', () {
    const context = VisualizationContext(
      dark: true,
      language: 'de-DE',
      rightToLeft: false,
      reducedMotion: true,
      textScale: 1.25,
      colors: VisualizationColors(
        background: 0xFF101214,
        surface: 0xFF1B1E21,
        text: 0xFFF2F3F5,
        muted: 0xFF9AA0A6,
        border: 0x33FFFFFF,
        accent: 0xFF4C8DFF,
      ),
    );

    test('carries the context the visualization reads and its colours', () {
      expect(jsonDecode(VisualizationHostMessage.context(context)), {
        'type': 'context',
        'context': {
          'theme': 'dark',
          'language': 'de-DE',
          'direction': 'ltr',
          'reducedMotion': true,
          'textScale': '1.25',
        },
        'colors': {
          'background': '#101214ff',
          'surface': '#1b1e21ff',
          'text': '#f2f3f5ff',
          'muted': '#9aa0a6ff',
          'border': '#ffffff33',
          'accent': '#4c8dffff',
        },
      });
    });

    test('sends Chart.js only to a visualization that asked for it', () {
      expect(jsonDecode(VisualizationHostMessage.finalize(html: '<p>x</p>')), {
        'type': 'finalize',
        'html': '<p>x</p>',
        'executeScripts': true,
      });
      expect(
        jsonDecode(
          VisualizationHostMessage.finalize(
            html: '<p>x</p>',
            chartSource: 'window.Chart = 1;',
          ),
        )['chartSource'],
        'window.Chart = 1;',
      );
    });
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
