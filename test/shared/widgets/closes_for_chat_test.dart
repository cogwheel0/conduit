import 'package:checks/checks.dart';
import 'package:conduit/features/chat/widgets/chat_comparison_widgets.dart';
import 'package:conduit/features/chat/widgets/chat_share_sheet.dart';
import 'package:conduit/features/chat/widgets/expanded_text_editor.dart';
import 'package:conduit/features/chat/widgets/modern_chat_input.dart';
import 'package:conduit/features/chat/widgets/openwebui_chat_settings_sheet.dart';
import 'package:conduit/features/chat/widgets/personal_valves_sheet.dart';
import 'package:conduit/features/hermes/widgets/hermes_jobs_sheet.dart';
import 'package:conduit/features/notes/widgets/audio_player_dialog.dart';
import 'package:conduit/features/release_notes/release_notes_presenter.dart';
import 'package:conduit/features/terminal/widgets/terminal_files_section.dart';
import 'package:conduit/features/terminal/widgets/terminal_sidebar_controls_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/discard_changes.dart';
import 'package:conduit/shared/widgets/markdown/markdown_config.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/models/personal_valves.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/providers/personal_valves_providers.dart';
import 'package:conduit_core/features/hermes/models/hermes_job.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';

import '../../support/attached_router.dart';

void main() {
  TerminalFileReadResult read(String name, String type) =>
      TerminalFileReadResult(fileName: name, contentType: type, text: 'x');
  for (final (what, open) in <(String, void Function(BuildContext, WidgetRef))>[
    (
      'what is new',
      (context, _) => showReleaseNotesSheet(
        context: context,
        currentVersion: '4.6.0',
        notes: const [],
      ),
    ),
    (
      "a terminal's file",
      (context, _) => showTerminalFileDialog(
        context,
        title: 'tides.txt',
        preview: read('tides.txt', 'text/plain'),
        onDownload: () {},
      ),
    ),
    (
      'a drawing in code',
      (context, _) => ConduitMarkdown.showCodePreviewSheet(
        context,
        code: '<svg/>',
        language: 'svg',
      ),
    ),
    (
      'Share',
      (context, _) => showChatShareSheet(
        context: context,
        conversation: Conversation(
          id: 'harbour',
          title: 'Harbour',
          createdAt: DateTime.utc(2026),
          updatedAt: DateTime.utc(2026),
        ),
      ),
    ),
    (
      'which responses to merge',
      (context, _) => showMergeSourcesSheet(
        context,
        group: const ChatComparisonGroup(parentId: 'ask', slots: []),
        candidates: const [],
      ),
    ),
    (
      'which models to compare',
      (context, ref) => showComparisonSetupSheet(context, ref),
    ),
    (
      'what applies to a chat',
      (context, ref) => showOpenWebUiChatSettings(context, ref),
    ),
    (
      'personal tool settings',
      (context, ref) => showPersonalToolSettings(context, ref),
    ),
    ('Hermes jobs', (context, _) => showHermesJobsSheet(context)),
    (
      "a terminal's server and view",
      (context, _) => showTerminalSidebarControlsSheet(context),
    ),
    (
      "a note's recording",
      (context, _) => AudioPlayerDialog.showLocal(
        context,
        filePath: '/nowhere/tides.m4a',
        fileName: 'tides.m4a',
      ),
    ),
  ]) {
    testWidgets('$what closes when a chat has to be seen', (tester) async {
      PlatformUiCapabilities.debugPlatformOverride = TargetPlatform.android;
      addTearDown(PlatformUiCapabilities.resetDebugOverrides);
      final app = await _pump(tester);
      open(app.context, app.ref);
      // A sheet comes after the frame in which the page's own chrome goes.
      await tester.pump();
      final route = app.pushed.routes.last;
      check(because: what, route.settings).isA<ClosesForChat>();
      // Before it is built: what it shows is not what this is about.
      route.navigator!.removeRoute(route);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    });
  }

  for (final (what, open) in <(String, void Function(BuildContext))>[
    (
      'in a code block',
      (context) => ConduitMarkdown.showCodePreviewSheet(
        context,
        code: '<input>',
        language: 'html',
      ),
    ),
    (
      'from a terminal',
      (context) => showTerminalFileDialog(
        context,
        title: 'tides.html',
        preview: read('tides.html', 'text/html'),
        onDownload: () {},
      ),
    ),
  ]) {
    testWidgets('a page $what, which can be in use, stays', (tester) async {
      final app = await _pump(tester);
      open(app.context);
      await tester.pump();
      final route = app.pushed.routes.last;
      check(route.settings).not((it) => it.isA<ClosesForChat>());
      check(route.settings).not((it) => it.isA<Page<dynamic>>());
      route.navigator!.removeRoute(route);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    });
  }

  testWidgets('the expanded editor closes for a tapped notification, and the '
      'message box has all of it, a word still being composed too', (
    tester,
  ) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [apiServiceProvider.overrideWithValue(null)],
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(body: ModernChatInput(onSendMessage: (_) {})),
        ),
      ),
    );
    await tester.pump();
    await tester.enterText(
      find.byType(EditableText),
      'First line\nSecond line\nThird line\nFourth line',
    );
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const ValueKey('composer-expand-button')));
    await tester.pumpAndSettle();
    final sheet = find.byType(ExpandedTextEditorSheet);
    await tester.showKeyboard(
      find.descendant(of: sheet, matching: find.byType(EditableText)),
    );
    const words = 'Tides at noon, みなと';
    tester.testTextInput.updateEditingValue(
      const TextEditingValue(
        text: words,
        selection: TextSelection.collapsed(offset: words.length),
        composing: TextRange(start: words.length - 3, end: words.length),
      ),
    );

    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).controller.text,
      words,
    );
  });

  for (final (where, holds) in [('the chat', true), ('another tab', false)]) {
    testWidgets('a form with changes in it, over $where, '
        '${holds ? 'stays, and what comes waits for it' : 'stays in its tab, '
                  'and nothing waits for it'}', (tester) async {
      final app = await _pump(tester);
      if (!holds) {
        app.router.go('/tab');
        await tester.pumpAndSettle();
      }
      final dirty = ValueNotifier(true);
      addTearDown(dirty.dispose);
      ThemedSheets.showCustom<void>(
        context: tester.element(find.text(holds ? 'the chat' : 'a tab')),
        routeSettings: const ClosesForChat(),
        builder: (_) => ValueListenableBuilder(
          valueListenable: dirty,
          builder: (_, dirty, _) => DiscardChangesScope(
            dirty: dirty,
            child: const SizedBox(height: 200, child: Text('a form')),
          ),
        ),
      ).ignore();
      await tester.pumpAndSettle();

      check(NavigationService.closeOverChat()).equals(!holds);
      await tester.pumpAndSettle();
      check(find.text('a form').evaluate()).isNotEmpty();
      if (!holds) return;

      dirty.value = false;
      await tester.pump();
      check(NavigationService.closeOverChat()).isTrue();
      await tester.pumpAndSettle();
      check(find.text('a form').evaluate()).isEmpty();
    });
  }
}

typedef _App = ({
  BuildContext context,
  WidgetRef ref,
  GoRouter router,
  _Pushed pushed,
});

Future<_App> _pump(WidgetTester tester) async {
  final pushed = _Pushed([]);
  late BuildContext context;
  late WidgetRef ref;
  final api = ApiService(
    serverConfig: const ServerConfig(
      id: 'harbour',
      name: 'Harbour',
      url: 'https://chat.example.test',
    ),
    workerManager: WorkerManager(),
  );
  final router = GoRouter(
    navigatorKey: NavigationService.navigatorKey,
    initialLocation: Routes.chat,
    observers: [pushed],
    routes: [
      StatefulShellRoute.indexedStack(
        builder: (_, _, shell) => shell,
        branches: [
          StatefulShellBranch(
            navigatorKey: NavigationService.chatNavigatorKey,
            observers: [_Pushed(pushed.routes)],
            routes: [
              GoRoute(
                path: Routes.chat,
                builder: (_, _) => Scaffold(
                  body: Consumer(
                    builder: (theContext, theRef, _) {
                      context = theContext;
                      ref = theRef;
                      return const Text('the chat');
                    },
                  ),
                ),
              ),
            ],
          ),
          StatefulShellBranch(
            routes: [
              GoRoute(
                path: '/tab',
                builder: (_, _) => const Scaffold(body: Text('a tab')),
              ),
            ],
          ),
        ],
      ),
    ],
  );
  addTearDown(router.dispose);
  attachRouterForTest(router);
  final container = ProviderContainer(
    overrides: [
      reviewerModeProvider.overrideWithValue(false),
      apiServiceProvider.overrideWithValue(api),
      activeServerProvider.overrideWith((ref) async => api.serverConfig),
      authTokenProvider3.overrideWithValue('token'),
      currentUserProvider2.overrideWithValue(null),
      modelsProvider.overrideWith(_Models.new),
      selectedModelProvider.overrideWithValue(null),
      hermesJobsProvider.overrideWith(_Jobs.new),
      openWebUiChatSettingsMenuEntryProvider.overrideWithValue(
        OpenWebUiChatSettingsMenuEntry.applied,
      ),
      personalValvesCommandAvailableProvider.overrideWithValue(true),
      personalValvesTargetsProvider.overrideWithValue(const [
        PersonalValvesTarget(
          kind: PersonalValvesTargetKind.tool,
          id: 'tides',
          label: 'Tides',
        ),
      ]),
    ],
  );
  addTearDown(container.dispose);
  container.listen(modelsProvider, (_, _) {});
  await container.read(modelsProvider.future);
  await container.read(activeServerProvider.future);
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp.router(
        routerConfig: router,
        localizationsDelegates: conduitLocalizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (context: context, ref: ref, router: router, pushed: pushed);
}

class _Pushed extends NavigatorObserver {
  _Pushed(this.routes);

  final List<Route<dynamic>> routes;

  @override
  void didPush(Route<dynamic> route, Route<dynamic>? previousRoute) =>
      routes.add(route);
}

class _Models extends Models {
  @override
  Future<List<Model>> build() async => const [];
}

class _Jobs extends HermesJobsController {
  @override
  Future<List<HermesJob>> build() async => const [];

  @override
  void opened() {}
}
