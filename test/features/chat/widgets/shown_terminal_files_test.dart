import 'dart:async';
import 'dart:convert';

import 'package:conduit/features/chat/widgets/shown_terminal_files.dart';
import 'package:conduit/features/terminal/models/terminal_models.dart';
import 'package:conduit/features/terminal/providers/terminal_providers.dart';
import 'package:conduit/features/terminal/services/terminal_service.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/features/web_embed/web_embed_server_rule.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:pdfrx/pdfrx.dart';

const _page = '/srv/harbour/tides.html';

List<Map<String, dynamic>> _output(Map<String, String> files, {int? page}) => [
  for (final (index, MapEntry(key: path, value: machine))
      in files.entries.indexed) ...[
    {
      'type': 'function_call',
      'call_id': 'c$index',
      'name': 'display_file',
      'arguments': '{}',
    },
    {
      'type': 'function_call_output',
      'call_id': 'c$index',
      'output': jsonEncode({
        'type': 'file',
        'source': 'open_terminal',
        'displayed': true,
        'machine_selector': machine,
        'path': path,
        'page': ?page,
        'content_type': path.endsWith('.png') ? 'image/png' : 'text/html',
      }),
    },
  ],
];

void main() {
  late _Terminals terminals;
  late ProviderContainer container;

  setUp(() {
    terminals = _Terminals();
    container = ProviderContainer(
      overrides: [
        terminalServiceProvider.overrideWithValue(terminals),
        webEmbedServerRuleProvider.overrideWithValue(''),
        terminalSessionScopeIdProvider.overrideWithValue('chat-1'),
      ],
    );
    addTearDown(container.dispose);
    container.read(selectedTerminalIdProvider.notifier).set('other');
  });

  Future<void> pumpReplies(WidgetTester tester, List<Widget> replies) =>
      tester.pumpWidget(
        UncontrolledProviderScope(
          container: container,
          child: MaterialApp(
            theme: AppTheme.light(TweakcnThemes.t3Chat),
            localizationsDelegates: conduitLocalizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: SingleChildScrollView(child: Column(children: replies)),
            ),
          ),
        ),
      );

  Widget reply(
    Map<String, String> files, {
    String id = 'a1',
    String? model,
    Map<String, String>? earlier,
    int versionIndex = -1,
    int? page,
  }) => ShownTerminalFiles(
    message: ChatMessage(
      id: id,
      role: 'assistant',
      content: '',
      timestamp: DateTime(2026),
      model: model,
      output: _output(files, page: page),
      versions: [
        if (earlier != null)
          ChatMessageVersion(
            id: '$id-0',
            content: '',
            timestamp: DateTime(2026),
            output: _output(earlier),
          ),
      ],
    ),
    versionIndex: versionIndex,
  );

  Future<void> pump(
    WidgetTester tester,
    Map<String, String> files, {
    String? model,
  }) => pumpReplies(tester, [reply(files, model: model)]);

  testWidgets('a tap reads the file from the terminal it names, and leaves '
      'the selected one', (tester) async {
    await pump(tester, {_page: 'box', '/srv/chart.png': 'box'});
    await tester.pumpAndSettle();
    // Nothing is asked of any terminal before a tap, for a picture either.
    expect(terminals.asked, isEmpty);

    await tester.tap(find.text('tides.html'));
    await tester.pumpAndSettle();

    expect(terminals.asked, ['list', 'read box $_page in chat-1']);
    expect(container.read(selectedTerminalIdProvider), 'other');
    // Where it is, and the page drawn, with its source a tap away.
    expect(find.text(_page), findsOneWidget);
    expect(find.byType(WebContentFrame), findsOneWidget);
    expect(find.text('<h1>Tides</h1>'), findsNothing);
    await tester.tap(find.text('Source'));
    await tester.pumpAndSettle();
    expect(find.byType(WebContentFrame), findsNothing);
    expect(find.text('<h1>Tides</h1>'), findsOneWidget);

    // Opened again, it is the file as it is by then.
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    terminals.read = const TerminalFileReadResult(
      fileName: 'tides.html',
      contentType: 'text/plain',
      text: '<h1>Low water</h1>',
    );
    await tester.tap(find.text('tides.html'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<WebContentFrame>(find.byType(WebContentFrame)).source,
      contains('Low water'),
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a path cannot pass for another one where it is shown', (
    tester,
  ) async {
    const path = '/srv/\u202Egnp.exe';
    await pump(tester, {path: 'box'});
    await tester.tap(find.text('_gnp.exe'));
    await tester.pumpAndSettle();

    expect(terminals.asked.last, 'read box $path in chat-1');
    expect(find.text('/srv/_gnp.exe'), findsOneWidget);
    expect(find.textContaining('\u202E'), findsNothing);
  });

  testWidgets('Download takes the file that was previewed', (tester) async {
    terminals.read = const TerminalFileReadResult(
      fileName: 'tides.txt',
      contentType: 'text/plain',
      path: '/srv/harbour/tides.txt',
      text: 'High water',
    );
    await pump(tester, {'tides.txt': 'box'});
    await tester.tap(find.text('tides.txt'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Download'));
    await tester.pumpAndSettle();

    expect(terminals.asked.last, 'download /srv/harbour/tides.txt');
    await tester.pumpAndSettle(const Duration(seconds: 6));
  });

  testWidgets("a terminal made per model is the reply's model's", (
    tester,
  ) async {
    await pump(tester, {_page: 'per-model'}, model: 'nova-reply');
    await tester.tap(find.text('tides.html'));
    await tester.pumpAndSettle();

    expect(terminals.asked.last, 'read per-model:nova-reply $_page in chat-1');
  });

  testWidgets('a file that cannot be opened says so', (tester) async {
    await pump(tester, {_page: 'gone', '/srv/late.html': 'box'});
    terminals.failure = StateError('unreachable');

    for (final name in ['tides.html', 'late.html']) {
      await tester.tap(find.text(name));
      await tester.pumpAndSettle();
      expect(find.text("The file couldn't be opened."), findsOneWidget);
      expect(find.byType(AlertDialog), findsNothing);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    }
    expect(terminals.asked, [
      'list',
      'list',
      'read box /srv/late.html in chat-1',
    ]);
  });

  testWidgets('a file that arrives after another chat opened is not shown', (
    tester,
  ) async {
    await pump(tester, {_page: 'box'});
    final held = terminals.held[_page] = Completer<void>();
    await tester.tap(find.text('tides.html'));
    await tester.pump();

    container.updateOverrides([
      terminalServiceProvider.overrideWithValue(terminals),
      webEmbedServerRuleProvider.overrideWithValue(''),
      terminalSessionScopeIdProvider.overrideWithValue('chat-2'),
    ]);
    held.complete();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a file being opened shows it, also when the reply is read '
      'again', (tester) async {
    final held = terminals.held[_page] = Completer<void>();
    await pump(tester, {_page: 'box'});
    await tester.tap(find.text('tides.html'));
    await tester.pump();
    await pump(tester, {_page: 'box', '/srv/late.html': 'box'});

    expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);
    // Nor does another tap on it read it twice.
    await tester.tap(find.text('tides.html'));
    held.complete();
    await tester.pumpAndSettle();
    expect(terminals.asked, ['list', 'read box $_page in chat-1']);
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.byType(AdaptiveProgressIndicator), findsNothing);
  });

  testWidgets('of two files, only the one tapped last opens', (tester) async {
    const later = '/srv/later.html';
    for (final failure in [null, StateError('unreachable')]) {
      final held = [
        for (final path in [_page, later])
          terminals.held[path] = Completer<void>(),
      ];
      await pumpReplies(tester, [
        reply({_page: 'box'}),
        reply({later: 'box'}, id: 'a2'),
      ]);
      await tester.tap(find.text('tides.html'));
      await tester.pump();
      await tester.tap(find.text('later.html'));
      await tester.pump();
      expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);

      held.last.complete();
      await tester.pumpAndSettle();
      expect(find.text(later), findsOneWidget);
      // The first read comes back, or fails, without a word.
      terminals.failure = failure;
      held.first.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      expect(find.text(_page), findsNothing);
      expect(find.text("The file couldn't be opened."), findsNothing);

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('of two taps on one file with another between, the last one '
      'opens it', (tester) async {
    const later = '/srv/later.html';
    for (final failure in [null, StateError('unreachable')]) {
      terminals.failure = null;
      final first = terminals.held[_page] = Completer<void>();
      terminals.held[later] = Completer<void>();
      await pump(tester, {_page: 'box', later: 'box'});
      await tester.tap(find.text('tides.html'));
      await tester.pump();
      await tester.tap(find.text('later.html'));
      await tester.pump();
      final last = terminals.held[_page] = Completer<void>();
      await tester.tap(find.text('tides.html'));
      await tester.pump();

      terminals.failure = failure;
      first.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byType(AlertDialog), findsNothing);
      expect(find.text("The file couldn't be opened."), findsNothing);
      expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);

      terminals.failure = null;
      last.complete();
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();
    }
  });

  testWidgets('a reply that went and came back opens its files anew', (
    tester,
  ) async {
    const later = '/srv/later.html';
    final other = reply({later: 'box'}, id: 'a2');
    final gone = terminals.held[_page] = Completer<void>();
    await pumpReplies(tester, [
      other,
      reply({_page: 'box'}),
    ]);
    await tester.tap(find.text('tides.html'));
    await tester.pump();
    await pumpReplies(tester, [other]);
    await pumpReplies(tester, [
      other,
      reply({_page: 'box'}),
    ]);
    expect(find.byType(AdaptiveProgressIndicator), findsNothing);

    terminals.held.remove(_page);
    await tester.tap(find.text('tides.html'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    gone.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('a file does not open over another version of the reply, whose '
      'own open meanwhile', (tester) async {
    const other = '/srv/other.html';
    final held = terminals.held[_page] = Completer<void>();
    Future<void> show(int version) => pumpReplies(tester, [
      reply({_page: 'box'}, earlier: {other: 'box'}, versionIndex: version),
    ]);
    await show(-1);
    await tester.tap(find.text('tides.html'));
    await tester.pump();
    await show(0);
    expect(find.byType(AdaptiveProgressIndicator), findsNothing);
    held.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.text('other.html'));
    await tester.pumpAndSettle();
    expect(find.text(other), findsOneWidget);
  });

  testWidgets("a file does not open for another model's answer in the reply's "
      'place, whose chip is free to tap', (tester) async {
    final held = terminals.held[_page] = Completer<void>();
    await pump(tester, {_page: 'per-model'}, model: 'nova-reply');
    await tester.tap(find.text('tides.html'));
    await tester.pump();
    expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);

    await pump(tester, {_page: 'per-model'}, model: 'luma-reply');
    expect(find.byType(AdaptiveProgressIndicator), findsNothing);
    held.complete();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);

    await tester.tap(find.text('tides.html'));
    await tester.pumpAndSettle();
    expect(terminals.asked.last, 'read per-model:luma-reply $_page in chat-1');
    expect(find.byType(AlertDialog), findsOneWidget);
  });

  testWidgets('a PDF opens at the page named last, also while it was '
      'read', (tester) async {
    const pdf = '/srv/tides.pdf';
    terminals.read = TerminalFileReadResult(
      fileName: 'tides.pdf',
      contentType: 'application/pdf',
      bytes: utf8.encode('%PDF-1.4'),
    );
    final held = terminals.held[pdf] = Completer<void>();
    await pumpReplies(tester, [
      reply({pdf: 'box'}, page: 1),
    ]);
    await tester.tap(find.text('tides.pdf'));
    await tester.pump();
    await pumpReplies(tester, [
      reply({pdf: 'box'}, page: 3),
    ]);
    expect(find.byType(AdaptiveProgressIndicator), findsOneWidget);
    held.complete();
    await tester.pump();
    await tester.pump();

    final viewer = tester.widget<PdfViewer>(find.byType(PdfViewer));
    expect(viewer.initialPageNumber, 3);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a picture that cannot be drawn says so', (tester) async {
    const drawing = '/srv/pier.svg';
    terminals.read = TerminalFileReadResult(
      fileName: 'pier.svg',
      contentType: 'image/svg+xml',
      bytes: utf8.encode('<svg xmlns="http://www.w3.org/2000/svg"/>'),
    );
    await pump(tester, {drawing: 'box'});
    await tester.tap(find.text('pier.svg'));
    await tester.pumpAndSettle();
    // Until it is decoded, or refused.
    final picture = find.byType(Image);
    await tester.runAsync(
      () => precacheImage(
        tester.widget<Image>(picture).image,
        tester.element(picture),
        onError: (_, _) {},
      ),
    );
    await tester.pumpAndSettle();

    expect(
      find.text('Preview unavailable. Use Download instead.'),
      findsOneWidget,
    );
  });
}

class _Api extends Mock implements ApiService {}

class _Terminals extends TerminalService {
  _Terminals() : super(_Api());

  final asked = <String>[];
  Object? failure;
  final held = <String, Completer<void>>{};
  var read = const TerminalFileReadResult(
    fileName: 'tides.html',
    contentType: 'text/plain',
    text: '<h1>Tides</h1>',
  );

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async {
    asked.add('list');
    return [
      for (final id in ['other', 'box', 'per-model'])
        TerminalServerInfo(
          kind: TerminalServerKind.system,
          selectionId: id,
          systemServerId: id,
          baseUrl: Uri.parse('https://owui.example/$id'),
          requiresModelContext: id == 'per-model',
        ),
    ];
  }

  /// Refused: saving a file asks the platform.
  @override
  Future<TerminalDownloadedFile> downloadFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    asked.add('download $path');
    throw StateError('refused');
  }

  @override
  Future<TerminalFileReadResult> readFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final model = server.modelId == null ? '' : ':${server.modelId}';
    asked.add('read ${server.selectionId}$model $path in $sessionScopeId');
    await held[path]?.future;
    if (failure case final failure?) throw failure;
    return read;
  }
}
