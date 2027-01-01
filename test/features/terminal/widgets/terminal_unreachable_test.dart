import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit/features/terminal/models/terminal_models.dart';
import 'package:conduit/features/terminal/providers/terminal_providers.dart';
import 'package:conduit/features/terminal/services/terminal_service.dart';
import 'package:conduit/features/terminal/widgets/terminal_sidebar_controls_sheet.dart';
import 'package:conduit/features/terminal/widgets/terminal_tab.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/widgets/adaptive_dropdown_field.dart';
import 'package:conduit/shared/widgets/on_screen_scope.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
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
    _Terminal terminal, {
    bool settle = true,
    Widget shown = const TerminalTab(),
    bool inSheet = false,
    bool autoConnect = false,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          terminalServiceProvider.overrideWithValue(terminal),
          terminalAutoConnectProvider.overrideWithValue(autoConnect),
        ],
        child: MaterialApp(
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: inSheet
              ? ConduitModalSheetSurface(child: shown)
              : Scaffold(body: shown),
        ),
      ),
    );
    settle ? await tester.pumpAndSettle() : await tester.pump();
    return ProviderScope.containerOf(tester.element(find.byWidget(shown)));
  }

  testWidgets('a terminal behind a closed sidebar is left alone, and its '
      'failures are told only to somebody who looks at it', (tester) async {
    final terminal = _Terminal();
    final onScreen = ValueNotifier(false);
    addTearDown(onScreen.dispose);
    await open(
      tester,
      terminal,
      autoConnect: true,
      shown: ValueListenableBuilder(
        valueListenable: onScreen,
        builder: (_, shown, child) =>
            OnScreenScope(onScreen: shown, child: child!),
        child: const TerminalTab(),
      ),
    );
    final l10n = AppLocalizations.of(
      tester.element(find.byType(TerminalTab)),
    )!;
    final notice = find.descendant(
      of: find.byType(SnackBar),
      matching: find.text(l10n.terminalFailedToConnect),
    );
    check(terminal.asked).equals(0);
    check(find.byType(SnackBar).evaluate()).isEmpty();

    // Opened, it is asked, and says that it can't be reached.
    terminal.readable = true;
    onScreen.value = true;
    await tester.pumpAndSettle();
    final once = terminal.asked;
    check(once).isGreaterThan(0);
    check(terminal.shells).equals(1);
    check(notice.evaluate()).length.equals(1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();

    // Closed and opened again, it goes on as it is.
    onScreen.value = false;
    await tester.pumpAndSettle();
    onScreen.value = true;
    await tester.pumpAndSettle();
    check(terminal.asked).equals(once);

    // Closed while it is asked for: nobody is told over the chat.
    final container = ProviderScope.containerOf(
      tester.element(find.byType(TerminalTab)),
    );
    onScreen.value = false;
    await tester.pumpAndSettle();
    container.invalidate(terminalSelectedServerProvider);
    await tester.pumpAndSettle();
    check(terminal.shells).equals(2);
    check(find.byType(SnackBar).evaluate()).isEmpty();
  });

  testWidgets('a folder that could not be read is not called empty', (
    tester,
  ) async {
    final terminal = _Terminal();
    final container = await open(tester, terminal);

    // Said once: by the list, without a notice beside it.
    check(find.text(_filesFailed).evaluate()).length.equals(1);
    check(find.text(_noFiles).evaluate()).isEmpty();

    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.console);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Listening Ports'));
    await tester.pumpAndSettle();
    check(find.text(_portsFailed).evaluate()).length.equals(1);
    check(find.text('No listening ports detected.').evaluate()).isEmpty();

    terminal.reachable = true;
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    check(find.text('No listening ports detected.').evaluate()).length
        .equals(1);

    container
        .read(terminalSidebarPanelProvider.notifier)
        .setPanel(TerminalSidebarPanel.files);
    await tester.pumpAndSettle();
    check(find.text(_noFiles).evaluate()).length.equals(1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('a terminal is to be selected only out of a list that was read', (
    tester,
  ) async {
    const select = 'Select a Terminal Server';
    const failed = 'Something went wrong. Please try again.';
    var list = Completer<List<TerminalServerInfo>>();
    final terminal = _Terminal()
      ..reachable = true
      ..servers = () => list.future;
    final container = await open(tester, terminal, settle: false);
    Future<void> onBoth(Finder shown, {bool toSelect = false}) async {
      for (final panel in TerminalSidebarPanel.values) {
        container.read(terminalSidebarPanelProvider.notifier).setPanel(panel);
        await tester.pump();
        await tester.pump();
        check(because: panel.name, shown.evaluate()).length.equals(1);
        check(
          because: panel.name,
          find.text(select).evaluate(),
        ).length.equals(toSelect ? 1 : 0);
      }
    }

    await onBoth(find.byType(AdaptiveProgressIndicator));

    // Said at once, though it is tried again by itself for a while.
    list.completeError(Exception('unreachable'));
    await onBoth(find.text(failed));

    // Asked for before the next try of its own, and once those have ended.
    for (final wait in const [Duration.zero, Duration(minutes: 2)]) {
      await tester.pump(wait);
      await onBoth(find.text(failed));
      list = Completer();
      await tester.tap(find.text('Retry'));
      await onBoth(find.byType(AdaptiveProgressIndicator));
      list.completeError(Exception('unreachable'));
      await onBoth(find.text(failed));
    }

    list = Completer();
    await tester.tap(find.text('Retry'));
    await onBoth(find.byType(AdaptiveProgressIndicator));
    list.complete([_server, _otherServer]);
    await tester.pump();
    final controller = container.read(terminalSelectionControllerProvider);
    await controller.select(null);
    await onBoth(find.text(select), toSelect: true);

    // Retry from a sheet that was opened before the list was read.
    var asked = 0;
    terminal.servers = () async {
      asked++;
      return [_server, _otherServer];
    };
    controller.retryAvailableServers();
    await tester.pump();
    check(asked).equals(0);
    await tester.pumpAndSettle();
  });

  testWidgets('a list half read keeps Retry, beside the terminals it has', (
    tester,
  ) async {
    const select = 'Select a Terminal Server';
    const failed = 'Something went wrong. Please try again.';
    final spinner = find.byType(AdaptiveProgressIndicator);
    HalfReadTerminalServers half(List<TerminalServerInfo> direct) =>
        HalfReadTerminalServers(direct, StackTrace.fromString('$direct'));
    final terminal = _Terminal()
      ..reachable = true
      ..servers = () async => half(const []);
    final container = await open(tester, terminal);
    check(find.text(failed).evaluate()).length.equals(1);
    check(find.text('No terminal servers available.').evaluate()).isEmpty();

    var list = Completer<List<TerminalServerInfo>>();
    terminal.servers = () => list.future;
    await tester.tap(find.text('Retry'));
    await tester.pump();
    check(spinner.evaluate()).length.equals(1);
    list.complete(half([_server, _otherServer]));
    await tester.pumpAndSettle();
    await container.read(terminalSelectionControllerProvider).select(null);
    await tester.pumpAndSettle();
    check(find.text(failed).evaluate()).length.equals(1);
    check(find.text(select).evaluate()).isEmpty();

    await open(tester, terminal, shown: const TerminalSidebarControlsSheet());
    await tester.pumpAndSettle();
    // Only what is missing is waited for, with a terminal selected or none.
    final picker = find.byType(AdaptiveDropdownField<String?>);
    for (final selected in [null, _server]) {
      if (selected != null) {
        list.complete(half([_server, _otherServer]));
        await tester.pumpAndSettle();
        await container
            .read(terminalSelectionControllerProvider)
            .select(selected);
        await tester.pumpAndSettle();
        check(find.text('Workspace').evaluate()).isNotEmpty();
      }
      check(find.text(failed).evaluate()).length.equals(1);
      list = Completer();
      await tester.tap(find.text('Retry'));
      await tester.pump();
      check(spinner.evaluate()).length.equals(1);
      check(find.text(failed).evaluate()).isEmpty();
      check(picker.evaluate()).length.equals(1);
    }
    list.complete([_server, _otherServer]);
    await tester.pumpAndSettle();
    check(find.text(failed).evaluate()).isEmpty();
    check(find.text('Workspace').evaluate()).isNotEmpty();
  });

  testWidgets('the sheet of the app has its views while the list is read, and '
      'after', (tester) async {
    final list = Completer<List<TerminalServerInfo>>();
    final container = await open(
      tester,
      _Terminal()..servers = () => list.future,
      settle: false,
      shown: const TerminalSidebarControlsSheet(),
      inSheet: true,
    );
    void views() {
      check(tester.takeException()).isNull();
      for (final name in ['Terminal', 'Files']) {
        check(because: name, find.text(name).evaluate()).length.equals(1);
      }
    }

    check(find.byType(AdaptiveProgressIndicator).evaluate()).length.equals(1);
    views();
    list.complete([_server, _otherServer]);
    await tester.pumpAndSettle();
    views();

    await tester.tap(find.text('Terminal'));
    check(container.read(terminalSidebarPanelProvider))
        .equals(TerminalSidebarPanel.console);
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets('a folder that did not open is told of while the one shown is '
      'read again', (tester) async {
    final terminal = _Terminal()
      ..reachable = true
      ..files = const [
        TerminalFileEntry(name: 'sea', path: '/sea', isDirectory: true),
      ];
    final container = await open(tester, terminal);
    terminal
      ..reachable = false
      ..again = Completer();
    await tester.tap(find.text('sea'));
    container
        .read(terminalSelectionControllerProvider)
        .requestTerminalRefresh();
    // A spinner turns, for the folder read again.
    await tester.pump();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 500));
    check(find.text(_filesFailed).evaluate()).length.equals(1);

    terminal.again!.complete(terminal.files);
    await tester.pumpAndSettle();
    check(find.text('sea').evaluate()).length.equals(1);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });
}

final _server = TerminalServerInfo(
  kind: TerminalServerKind.direct,
  selectionId: 'https://terminal.example',
  baseUrl: Uri.parse('https://terminal.example'),
  name: 'Workspace',
);
final _otherServer = TerminalServerInfo(
  kind: TerminalServerKind.direct,
  selectionId: 'https://other.example',
  baseUrl: Uri.parse('https://other.example'),
  name: 'Other',
);

class _Api extends Mock implements ApiService {}

class _Terminal extends TerminalService {
  _Terminal() : super(_Api());

  bool reachable = false;

  /// Its files and ports are, but no shell opens.
  bool readable = false;

  /// The requests for a terminal, and for a shell of it.
  int asked = 0;
  int shells = 0;
  List<TerminalFileEntry> files = const [];

  Future<List<TerminalServerInfo>> Function() servers = () async => [_server];

  /// The answer to the folder shown, once it is asked for again.
  Completer<List<TerminalFileEntry>>? again;

  Future<T> _answer<T>(T value) async {
    asked++;
    return reachable || readable ? value : throw StateError('unreachable');
  }

  @override
  String? authTokenForServer(TerminalServerInfo server) => 'token';

  @override
  Future<TerminalSessionInfo> createSession(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) async {
    shells++;
    throw StateError('unreachable');
  }

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() => servers();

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
  }) => directory == '/' && again != null ? again!.future : _answer(files);

  @override
  Future<List<TerminalListeningPort>> getListeningPorts(
    TerminalServerInfo server, {
    required String sessionScopeId,
  }) => _answer(const []);
}
