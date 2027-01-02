import 'dart:async';
import 'dart:convert';

import 'package:conduit/features/terminal/models/terminal_models.dart';
import 'package:conduit/features/terminal/providers/terminal_providers.dart';
import 'package:conduit/features/terminal/services/terminal_service.dart';
import 'package:conduit/features/terminal/widgets/terminal_console_section.dart';
import 'package:conduit/features/terminal/widgets/terminal_shells_sheet.dart';
import 'package:conduit/features/terminal/widgets/terminal_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show systemTerminalLiveFeaturesProvider;
import 'package:conduit_core/sync/sync_api_client.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

void main() {
  /// The console of [server], and the shells it was asked to join.
  Future<(_Service, AppLocalizations, List<String>, ValueNotifier<bool>)> open(
    WidgetTester tester,
    TerminalServerInfo server,
  ) async {
    final service = _Service(server);
    final active = ValueNotifier<bool>(true);
    addTearDown(active.dispose);
    final joined = <String>[];
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          terminalServiceProvider.overrideWithValue(service),
          terminalAutoConnectProvider.overrideWithValue(false),
          systemTerminalLiveFeaturesProvider.overrideWithValue(false),
          appDatabaseProvider.overrideWithValue(null),
          syncApiClientProvider.overrideWithValue(_Chats()),
          terminalChannelConnectorProvider.overrideWithValue((
            uri, {
            required kind,
            required service,
          }) {
            final channel = _Channel();
            if (uri.path.contains('/api/terminals/')) {
              joined.add(uri.pathSegments.last);
              channel._incoming
                ..add('{"type":"output","start":0,"end":2}')
                ..add(utf8.encode('hi'));
            }
            return channel;
          }),
        ],
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: ValueListenableBuilder<bool>(
            valueListenable: active,
            builder: (_, active, _) =>
                Scaffold(body: TerminalTab(isActive: active)),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final tab = tester.element(find.byType(TerminalTab));
    ProviderScope.containerOf(tab)
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.console);
    await tester.pumpAndSettle();
    return (service, AppLocalizations.of(tab)!, joined, active);
  }

  testWidgets('lists the shells that run, opens one and ends one', (
    tester,
  ) async {
    final (service, l10n, joined, active) = await open(
      tester,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'box',
        systemServerId: 'box',
        baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
      ),
    );
    final shells = find.bySemanticsLabel(l10n.terminalShells);

    await tester.tap(shells.first);
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalShellUnnamed), findsOneWidget);
    // One that ended meanwhile is said, in the list, and no other opens.
    final running = service._running;
    service._running = [running.first];
    await tester.tap(find.text('vim'));
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalOpenShellFailed), findsOneWidget);
    expect(find.text('vim'), findsNothing);
    expect(joined, isEmpty);
    service._running = running;
    await tester.tap(find.text(l10n.terminalShellUnnamed));
    await tester.pumpAndSettle();
    expect(joined, ['s-2']);
    expect(find.byType(TerminalShellsSheet), findsNothing);

    joined.clear();
    await tester.tap(shells.first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('vim'));
    await tester.pumpAndSettle();
    expect(joined, ['s-1']);
    expect(find.byType(TerminalShellsSheet), findsNothing);

    // The one shown is marked; ending one asks first.
    await tester.tap(shells.first);
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalShellShown), findsOneWidget);
    final end = find.descendant(
      of: find.byKey(const ValueKey('terminal-shell-s-2')),
      matching: find.byType(TerminalEndShellButton),
    );
    for (final (answer, ended) in [
      (l10n.cancel, <String>[]),
      (l10n.terminalEndShell, ['s-2']),
    ]) {
      await tester.tap(end);
      await tester.pumpAndSettle();
      await tester.tap(find.text(answer).last);
      await tester.pumpAndSettle();
      expect(service.ended, ended);
    }
    expect(end, findsNothing);
    expect(find.text('vim'), findsOneWidget);

    // Of a page that is left, nothing stays.
    active.value = false;
    await tester.pumpAndSettle();
    expect(find.byType(TerminalShellsSheet), findsNothing);
  });

  testWidgets(
    'the badge stays on one line beside three buttons at large text',
    (tester) async {
      tester.view
        ..physicalSize = const Size(412, 900)
        ..devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 1.75;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final (_, l10n, _, _) = await open(
        tester,
        TerminalServerInfo(
          kind: TerminalServerKind.system,
          selectionId: 'box',
          systemServerId: 'box',
          baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
        ),
      );
      await tester.tap(find.bySemanticsLabel(l10n.terminalConnectAction));
      await tester.pumpAndSettle();

      expect(find.bySemanticsLabel(l10n.terminalShells), findsOneWidget);
      final badge = tester.renderObject<RenderParagraph>(
        find.descendant(
          of: find.text(l10n.terminalConnectedStatus),
          matching: find.byType(RichText),
        ),
      );
      final lines = badge
          .getBoxesForSelection(
            TextSelection(
              baseOffset: 0,
              extentOffset: l10n.terminalConnectedStatus.length,
            ),
          )
          .map((box) => box.top)
          .toSet();
      expect(lines, hasLength(1));
    },
  );

  testWidgets('a list that comes late brings no ended shell back, and no name '
      'comes in disguise', (tester) async {
    final (service, l10n, _, _) = await open(
      tester,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'box',
        systemServerId: 'box',
        baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
      ),
    );
    service._running = const [
      TerminalLiveShell(id: 's-2'),
      TerminalLiveShell(id: 's-1', program: 'top\u202Egnp.exe'),
    ];
    await tester.tap(find.bySemanticsLabel(l10n.terminalShells).first);
    await tester.pumpAndSettle();
    expect(find.text('top_gnp.exe'), findsOneWidget);

    Future<void> end(String id) async {
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey('terminal-shell-$id')),
          matching: find.byType(TerminalEndShellButton),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.terminalEndShell).last);
      await tester.pumpAndSettle();
    }

    final late = service.nextList = Completer<void>();
    await end('s-2');
    await end('s-1');
    expect(service.ended, ['s-2', 's-1']);
    expect(find.text(l10n.terminalShellsNone), findsOneWidget);
    late.complete();
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalShellsNone), findsOneWidget);
    expect(find.byType(TerminalEndShellButton), findsNothing);
  });

  testWidgets('a shell goes from the list at the press, and a refusal is told '
      'once, also where the list was left', (tester) async {
    final (service, l10n, _, _) = await open(
      tester,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'box',
        systemServerId: 'box',
        baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
      ),
    );
    await tester.tap(find.bySemanticsLabel(l10n.terminalShells).first);
    await tester.pumpAndSettle();
    Future<void> end(String id) async {
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey('terminal-shell-$id')),
          matching: find.byType(TerminalEndShellButton),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.terminalEndShell).last);
      await tester.pumpAndSettle();
    }

    final back = find.byKey(const ValueKey('terminal-shell-s-1'));
    service.ending['s-1'] = Completer<void>();
    await end('s-1');
    expect(back, findsNothing);
    service.ending['s-1']!.completeError(StateError('not ended'));
    await tester.pumpAndSettle();
    expect(back, findsOneWidget);
    expect(find.text(l10n.terminalEndShellFailed), findsOneWidget);
    await tester.pump(const Duration(seconds: 12));
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalEndShellFailed), findsNothing);

    for (final id in ['s-1', 's-2']) {
      service.ending[id] = Completer<void>();
      await end(id);
    }
    expect(find.text(l10n.terminalShellsNone), findsOneWidget);
    // A tapped notification closes it, and it is opened again.
    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    await tester.tap(find.bySemanticsLabel(l10n.terminalShells).first);
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalShellsNone), findsOneWidget);

    service.ending['s-1']!.complete();
    service.ending['s-2']!.completeError(StateError('not ended'));
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalEndShellFailed), findsOneWidget);
    // The list that is open by then has the refused one again.
    expect(back, findsNothing);
    expect(
      find.byKey(const ValueKey('terminal-shell-s-2')),
      findsOneWidget,
    );
    expect(service.ended, ['s-1', 's-1', 's-2']);
  });

  testWidgets('shells of other chats stand apart with their chat, open here '
      'unless that was deleted, and end', (tester) async {
    final (service, l10n, joined, _) = await open(
      tester,
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'box',
        systemServerId: 'box',
        baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
      ),
    );
    service
      .._running = const []
      ..elsewhere = const [
        TerminalLiveShell(id: 'of-gone', program: 'make', chatId: 'chat-2'),
        TerminalLiveShell(id: 'of-temporary', chatId: 'temporary:a:b'),
      ];
    await tester.tap(find.bySemanticsLabel(l10n.terminalShells).first);
    await tester.pumpAndSettle();
    expect(find.text(l10n.terminalShellsNone), findsOneWidget);
    expect(find.text(l10n.terminalShellsOtherChats), findsOneWidget);
    expect(find.text(l10n.terminalShellDeletedChat), findsOneWidget);
    expect(find.text(l10n.temporaryChat), findsOneWidget);

    await tester.tap(find.text('make'));
    await tester.pumpAndSettle();
    expect(joined, isEmpty);
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('terminal-shell-of-gone')),
        matching: find.byType(TerminalEndShellButton),
      ),
    );
    await tester.pumpAndSettle();
    expect(service.ended, isEmpty);
    await tester.tap(find.text(l10n.terminalEndShell).last);
    await tester.pumpAndSettle();
    expect(service.ended, ['elsewhere: of-gone']);

    await tester.tap(find.text(l10n.temporaryChat));
    await tester.pumpAndSettle();
    expect(joined, ['of-temporary']);
  });

  testWidgets('a direct terminal\'s list says that it isn\'t everybody\'s', (
    tester,
  ) async {
    for (final direct in [true, false]) {
      final (_, l10n, _, _) = await open(
        tester,
        direct
            ? TerminalServerInfo(
                kind: TerminalServerKind.direct,
                selectionId: 'https://terminal.example',
                baseUrl: Uri.parse('https://terminal.example'),
                apiKey: 'shared',
              )
            : TerminalServerInfo(
                kind: TerminalServerKind.system,
                selectionId: 'box',
                systemServerId: 'box',
                baseUrl: Uri.parse('https://owui.example/api/v1/terminals/box'),
              ),
      );
      await tester.tap(find.bySemanticsLabel(l10n.terminalShells).first);
      await tester.pumpAndSettle();
      expect(find.text('vim'), findsOneWidget);
      expect(
        find.textContaining(l10n.terminalShellsNoteDirect),
        direct ? findsOneWidget : findsNothing,
      );
      await tester.pumpWidget(const SizedBox());
    }
  });
}

/// A server that has no chat any more.
final class _Chats extends Mock implements SyncApiClient {
  @override
  Future<bool> probeChatExists(String id) async => false;
}

final class _Service extends Mock implements TerminalService {
  _Service(this.server);

  final TerminalServerInfo server;
  final List<String> ended = <String>[];
  int listed = 0;
  List<TerminalLiveShell> elsewhere = const [];
  List<TerminalLiveShell> _running = const [
    TerminalLiveShell(id: 's-2'),
    TerminalLiveShell(id: 's-1', program: 'vim'),
  ];

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => [server];

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async => const {};

  @override
  Future<TerminalServerFeatures> getFeatures(
    TerminalServerInfo server, {
    String? sessionScopeId,
  }) async => const TerminalServerFeatures(events: true);

  @override
  Future<String?> getCwd(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async => '/work';

  @override
  Future<List<TerminalFileEntry>> listFiles(
    TerminalServerInfo server,
    String directory, {
    required String sessionScopeId,
  }) async => const [];

  @override
  Future<List<TerminalListeningPort>> getListeningPorts(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async => const [];

  @override
  Future<List<TerminalLiveShell>> liveShells(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    listed++;
    return _running;
  }

  @override
  Future<(List<TerminalLiveShell>, List<TerminalLiveShell>)>
  runningShellsByPage(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    final hold = nextList;
    nextList = null;
    final running = await liveShells(server, sessionScopeId: sessionScopeId);
    await hold?.future;
    return (running, elsewhere);
  }

  @override
  Future<String?> scopeOfShell(
    TerminalServerInfo server,
    String id, {
    required String sessionScopeId,
  }) async {
    final live = await liveShells(server, sessionScopeId: sessionScopeId);
    if (live.any((shell) => shell.id == id)) return sessionScopeId;
    return elsewhere.where((shell) => shell.id == id).firstOrNull?.chatId;
  }

  /// Holds the next list, as it is then, until completed.
  Completer<void>? nextList;

  /// Holds the end of a shell until completed.
  final ending = <String, Completer<void>>{};

  @override
  Future<void> endShell(
    TerminalServerInfo server,
    String id, {
    required String sessionScopeId,
    bool elsewhere = false,
  }) async {
    ended.add(elsewhere ? 'elsewhere: $id' : id);
    await ending[id]?.future;
    this.elsewhere = [...this.elsewhere.where((shell) => shell.id != id)];
    _running = [..._running.where((shell) => shell.id != id)];
  }

  @override
  Future<TerminalSessionInfo> createSession(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async => TerminalSessionInfo(
    serverSelectionId: server.selectionId,
    sessionId: 'new',
    sessionScopeId: sessionScopeId,
  );

  @override
  String? authTokenForServer(TerminalServerInfo server) => 'token';

  @override
  Uri buildWebSocketUri(TerminalServerInfo server, String sessionId) =>
      Uri.parse('wss://terminal.example/api/terminals/$sessionId');

  @override
  Uri buildEventsWebSocketUri(TerminalServerInfo server) =>
      Uri.parse('wss://terminal.example/events');
}

final class _Channel implements WebSocketChannel {
  final StreamController<dynamic> _incoming = StreamController<dynamic>();

  @override
  Stream<dynamic> get stream => _incoming.stream;

  @override
  WebSocketSink get sink => _Sink();

  @override
  Future<void> get ready => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Sink implements WebSocketSink {
  @override
  void add(Object? data) {}

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {}

  @override
  Future<void> get done => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
