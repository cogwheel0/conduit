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
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';

const _page = '/srv/harbour/tides.html';

List<Map<String, dynamic>> _output(Map<String, String> files) => [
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
        terminalSessionScopeIdProvider.overrideWithValue('chat-1'),
      ],
    );
    addTearDown(container.dispose);
    container.read(selectedTerminalIdProvider.notifier).set('other');
  });

  Future<void> pump(
    WidgetTester tester,
    Map<String, String> files, {
    String? model,
  }) => tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light(TweakcnThemes.t3Chat),
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: SingleChildScrollView(
            child: ShownTerminalFiles(
              message: ChatMessage(
                id: 'a1',
                role: 'assistant',
                content: '',
                timestamp: DateTime(2026),
                model: model,
                output: _output(files),
              ),
              versionIndex: -1,
            ),
          ),
        ),
      ),
    ),
  );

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
    // Where it is, and the page as its source.
    expect(find.text(_page), findsOneWidget);
    expect(find.text('<h1>Tides</h1>'), findsOneWidget);
  });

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
    final held = terminals.held = Completer<void>();
    await tester.tap(find.text('tides.html'));
    await tester.pump();

    container.updateOverrides([
      terminalServiceProvider.overrideWithValue(terminals),
      terminalSessionScopeIdProvider.overrideWithValue('chat-2'),
    ]);
    held.complete();
    await tester.pumpAndSettle();

    expect(find.byType(AlertDialog), findsNothing);
  });
}

class _Api extends Mock implements ApiService {}

class _Terminals extends TerminalService {
  _Terminals() : super(_Api());

  final asked = <String>[];
  Object? failure;
  Completer<void>? held;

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

  @override
  Future<TerminalFileReadResult> readFile(
    TerminalServerInfo server,
    String path, {
    required String sessionScopeId,
  }) async {
    final model = server.modelId == null ? '' : ':${server.modelId}';
    asked.add('read ${server.selectionId}$model $path in $sessionScopeId');
    await held?.future;
    if (failure case final failure?) throw failure;
    return const TerminalFileReadResult(
      fileName: 'tides.html',
      contentType: 'text/plain',
      text: '<h1>Tides</h1>',
    );
  }
}
