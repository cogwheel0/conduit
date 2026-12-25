import 'dart:async';
import 'dart:convert';

import 'package:conduit/features/chat/widgets/artifact_page_view.dart';
import 'package:conduit/features/chat/widgets/made_artifacts.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/theme/app_theme.dart';
import 'package:conduit/shared/theme/tweakcn_themes.dart';
import 'package:conduit/shared/widgets/platform_ui/platform_ui.dart'
    show PlatformUiCapabilities;
import 'package:conduit/shared/widgets/web_content_embed.dart';
import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

const _card = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
const _list = '1c7a3d2f-7b64-4a1f-9a66-4d2a7a2a8a21';

final _session = NotifierProvider<_Session, Object>(_Session.new);

class _Session extends Notifier<Object> {
  @override
  Object build() => Object();

  void next() => state = Object();
}

List<Map<String, dynamic>> _output(Map<String, String> made) => [
  for (final (index, MapEntry(key: id, value: title))
      in made.entries.indexed) ...[
    {
      'type': 'function_call',
      'call_id': 'c$index',
      'name': 'manage_artifact',
      'tool_id': 'builtin:manage_artifact',
      'arguments': '{"method":"create"}',
    },
    {
      'type': 'function_call_output',
      'call_id': 'c$index',
      'output': jsonEncode({'status': 'success', 'id': id, 'title': title}),
    },
  ],
];

ArtifactPage _page({bool anySite = true}) => ArtifactPage(
  document: '<p>Card</p>',
  baseUrl: 'https://embed.conduit.local/',
  hosts: const ['https://chat.example.com'],
  anySite: anySite,
  loadsOtherSites: !anySite,
  webAddress: Uri.parse('https://chat.example.com/artifacts/$_card'),
  opening: 'opened-now',
);

/// Its web view is sure to run the scripts that hold a page in.
const _iPhone = TargetPlatformVariant({TargetPlatform.iOS});

void main() {
  late ProviderContainer container;
  late List<String> asked;
  late Future<ArtifactPage> Function() answer;

  setUp(() {
    asked = [];
    answer = () async => _page();
    final workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 's1',
        name: 'Harbour',
        url: 'https://chat.example.com',
      ),
      workerManager: workers,
    );
    addTearDown(api.dispose);
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        openWebUiAuthSessionEpochProvider.overrideWith(
          (ref) => ref.watch(_session),
        ),
        openArtifactProvider.overrideWithValue((
          artifact, {
          required dark,
          required language,
          bridge,
        }) {
          asked.add(artifact.id);
          return answer();
        }),
      ],
    );
    addTearDown(container.dispose);
  });

  Future<AppLocalizations> pump(
    WidgetTester tester,
    Map<String, String> made, {
    Map<String, String>? earlier,
    int versionIndex = -1,
    Map<String, String>? inAnotherAnswer,
  }) async {
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light(TweakcnThemes.t3Chat),
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: Column(
              children: [
                MadeArtifacts(
                  message: ChatMessage(
                    id: 'a1',
                    role: 'assistant',
                    content: '',
                    timestamp: DateTime(2026),
                    output: _output(made),
                    versions: [
                      if (earlier != null)
                        ChatMessageVersion(
                          id: 'a0',
                          content: '',
                          timestamp: DateTime(2026),
                          output: _output(earlier),
                        ),
                    ],
                  ),
                  versionIndex: versionIndex,
                ),
                if (inAnotherAnswer != null)
                  MadeArtifacts(
                    message: ChatMessage(
                      id: 'a2',
                      role: 'assistant',
                      content: '',
                      timestamp: DateTime(2026),
                      output: _output(inAnotherAnswer),
                    ),
                    versionIndex: -1,
                  ),
              ],
            ),
          ),
        ),
      ),
    );
    return AppLocalizations.of(
      tester.element(find.byType(MadeArtifacts).first),
    )!;
  }

  testWidgets('the version on screen shows what it made, and asks for nothing '
      'before a tap', (tester) async {
    final l10n = await pump(
      tester,
      {_card: 'Gift card', _list: ''},
      earlier: {_list: 'Packing'},
    );
    expect(find.text('Gift card'), findsOneWidget);
    expect(find.text(l10n.artifactUntitled), findsOneWidget);

    await pump(
      tester,
      {_card: 'Gift card'},
      earlier: {_list: 'Packing'},
      versionIndex: 0,
    );
    expect(find.text('Gift card'), findsNothing);
    expect(find.text('Packing'), findsOneWidget);
    expect(asked, isEmpty);
  });

  testWidgets('a tap opens the page, held to its server only where the server '
      'holds it', (tester) async {
    for (final anySite in [true, false]) {
      answer = () async => _page(anySite: anySite);
      final l10n = await pump(tester, {_card: 'Gift card'});
      await tester.tap(find.text('Gift card'));
      await tester.pumpAndSettle();
      final frame = tester.widget<WebContentFrame>(
        find.byType(WebContentFrame),
      );
      expect(frame.source, '<p>Card</p>');
      expect(frame.offline, isTrue);
      expect(frame.anySite, anySite);
      expect(frame.hosts, ['https://chat.example.com']);
      expect(
        find.text(l10n.htmlFileMissingParts),
        anySite ? findsNothing : findsOneWidget,
      );
      await tester.tap(find.text(l10n.close));
      await tester.pumpAndSettle();
      expect(find.byType(ArtifactPageView), findsNothing);
    }
    expect(asked, [_card, _card]);
  }, variant: _iPhone);

  testWidgets('a page and the question over it go with the account', (
    tester,
  ) async {
    final l10n = await pump(tester, {_card: 'Gift card'});
    await tester.tap(find.text('Gift card'));
    await tester.pumpAndSettle();
    // Its own alert would stay.
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    expect(PlatformUiCapabilities.usesNativeIOS26, isTrue);
    tester.widget<WebContentFrame>(find.byType(WebContentFrame))
      ..onLink!(
        Uri.parse('https://chat.example.com/view/opened-now/about.html'),
      )
      ..onLink!(Uri.parse('https://tides.example/b'));
    await tester.pumpAndSettle();
    expect(find.text(l10n.mcpAppOpenLinkTitle), findsOneWidget);
    expect(
      find.text('https://chat.example.com/artifacts/$_card'),
      findsOneWidget,
    );

    container.read(_session.notifier).next();
    await tester.pumpAndSettle();
    expect(find.text(l10n.mcpAppOpenLinkTitle), findsNothing);
    expect(find.byType(ArtifactPageView), findsNothing);
    expect(find.byType(MadeArtifacts), findsOneWidget);
  }, variant: _iPhone);

  testWidgets('of three taps, in any answer, the last one opens, also on the '
      'page tapped first', (tester) async {
    final answers = <Completer<ArtifactPage>>[];
    answer = () => (answers..add(Completer())).last.future;
    final l10n = await pump(
      tester,
      {_card: 'Gift card'},
      inAnotherAnswer: {_list: 'Packing'},
    );
    for (final title in ['Gift card', 'Packing', 'Gift card']) {
      await tester.tap(find.text(title));
      await tester.pump();
    }
    expect(asked, [_card, _list, _card]);
    answers.first.completeError(
      const ArtifactRefusedException(ArtifactRefusal.gone),
    );
    answers[1].complete(_page());
    await tester.pump();
    expect(find.text(l10n.artifactGone), findsNothing);
    expect(find.byType(ArtifactPageView), findsNothing);
    answers.last.complete(_page());
    await tester.pumpAndSettle();
    expect(find.byType(ArtifactPageView), findsOneWidget);
  }, variant: _iPhone);

  testWidgets('a page that arrives under another account is not shown', (
    tester,
  ) async {
    final arrives = Completer<ArtifactPage>();
    answer = () => arrives.future;
    await pump(tester, {_card: 'Gift card'});
    await tester.tap(find.text('Gift card'));
    await tester.pump();
    container.read(_session.notifier).next();
    arrives.complete(_page());
    await tester.pumpAndSettle();
    expect(find.byType(ArtifactPageView), findsNothing);
  }, variant: _iPhone);

  testWidgets('a refusal says why, the chip stays, and the browser is offered '
      'where it can help', (tester) async {
    final l10n = await pump(tester, {_card: 'Gift card'});
    for (final (reason, words, browser) in [
      (ArtifactRefusal.offline, l10n.artifactOffline, false),
      (ArtifactRefusal.gone, l10n.artifactGone, false),
      (ArtifactRefusal.tooLarge, l10n.artifactTooLarge, true),
    ]) {
      answer = () async => throw ArtifactRefusedException(reason);
      await tester.tap(find.text('Gift card'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(words), findsOneWidget);
      expect(
        find.text(l10n.terminalOpenInBrowserAction),
        browser ? findsOneWidget : findsNothing,
      );
      expect(find.byType(ArtifactPageView), findsNothing);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('Gift card'), findsOneWidget);
    }
  }, variant: _iPhone);
}
