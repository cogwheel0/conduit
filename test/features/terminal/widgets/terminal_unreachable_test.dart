import 'package:conduit/features/navigation/providers/sidebar_search_providers.dart';
import 'package:conduit/features/terminal/models/terminal_models.dart';
import 'package:conduit/features/terminal/providers/terminal_providers.dart';
import 'package:conduit/features/terminal/services/terminal_service.dart';
import 'package:conduit/features/terminal/widgets/terminal_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mocktail/mocktail.dart';

const _noFiles = 'No files in this directory.';
const _filesFailed = 'Unable to load terminal files.';
const _portsFailed = 'Unable to load listening ports.';

void main() {
  Future<ProviderContainer> open(
    WidgetTester tester,
    _Terminal terminal,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          terminalServiceProvider.overrideWithValue(terminal),
          terminalAutoConnectProvider.overrideWithValue(false),
        ],
        child: const MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: TerminalTab()),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return ProviderScope.containerOf(tester.element(find.byType(TerminalTab)));
  }

  testWidgets('a folder that could not be read is not called empty', (
    tester,
  ) async {
    final terminal = _Terminal();
    final container = await open(tester, terminal);

    // Said once: by the list, without a notice beside it.
    expect(find.text(_filesFailed), findsOneWidget);
    expect(find.text(_noFiles), findsNothing);

    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.console);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Listening Ports'));
    await tester.pumpAndSettle();
    expect(find.text(_portsFailed), findsOneWidget);
    expect(find.text('No listening ports detected.'), findsNothing);

    terminal.reachable = true;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(find.text('No listening ports detected.'), findsOneWidget);

    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.files);
    await tester.pumpAndSettle();
    expect(find.text(_noFiles), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a search that finds nothing does not call the folder empty', (
    tester,
  ) async {
    final container = await open(
      tester,
      _Terminal()
        ..reachable = true
        ..files = const [
          TerminalFileEntry(name: 'a.txt', path: '/a.txt', isDirectory: false),
        ],
    );
    container.read(sidebarSearchFieldControllerProvider).text = 'zebra';
    await tester.pumpAndSettle();
    expect(find.text('No results'), findsOneWidget);
    expect(find.text(_noFiles), findsNothing);
  });
}

class _Api extends Mock implements ApiService {}

class _Terminal extends TerminalService {
  _Terminal() : super(_Api());

  bool reachable = false;
  List<TerminalFileEntry> files = const [];

  Future<T> _answer<T>(T value) async =>
      reachable ? value : throw StateError('unreachable');

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async => [
    TerminalServerInfo(
      kind: TerminalServerKind.direct,
      selectionId: 'https://terminal.example',
      baseUrl: Uri.parse('https://terminal.example'),
      name: 'Workspace',
    ),
  ];

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async => {};

  @override
  Future<TerminalServerFeatures> getFeatures(
    TerminalServerInfo server, {
    String? sessionScopeId,
  }) => _answer(const TerminalServerFeatures());

  @override
  Future<String?> getCwd(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) => _answer('/');

  @override
  Future<List<TerminalFileEntry>> listFiles(
    TerminalServerInfo server,
    String directory, {
    required String sessionScopeId,
  }) => _answer(files);

  @override
  Future<List<TerminalListeningPort>> getListeningPorts(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) => _answer(const []);
}
