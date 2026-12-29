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
import 'package:flutter/services.dart';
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
  id: _card,
);

/// Its web view is sure to run the scripts that hold a page in.
const _iPhone = TargetPlatformVariant({TargetPlatform.iOS});

final _client = NotifierProvider<_Client, ApiService?>(_Client.new);

class _Client extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  set now(ApiService api) => state = api;
}

class _Server extends ApiService {
  _Server(
    WorkerManager workers, {
    String id = 's1',
    String url = 'https://chat.example.com',
  }) : super(
         serverConfig: ServerConfig(id: id, name: 'Harbour', url: url),
         workerManager: workers,
       );

  final saved = <(String, Object?)>[];
  Completer<void>? holds;

  @override
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) async =>
      (title: 'Gift card 2', mayWrite: true);

  @override
  Future<void> saveArtifactState(
    String id,
    String key,
    Object? value, {
    required String client,
  }) async {
    saved.add((key, value));
    await holds?.future;
  }
}

void main() {
  late ProviderContainer container;
  late List<String> asked;
  late _Server api;
  late WorkerManager workers;
  late Future<ArtifactPage> Function() answer;

  setUp(() {
    asked = [];
    answer = () async => _page();
    workers = WorkerManager(maxConcurrentTasks: 1);
    addTearDown(workers.dispose);
    api = _Server(workers);
    addTearDown(api.dispose);
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_client) ?? api),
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
    PlatformUiCapabilities.debugIOSMajorVersionOverride = 26;
    PlatformUiCapabilities.debugNativeIOS26Override = true;
    addTearDown(PlatformUiCapabilities.resetDebugOverrides);
    expect(PlatformUiCapabilities.usesNativeIOS26, isTrue);
    // As the plugin does: another alert takes down the one there, and one
    // without an action never shows.
    final alerts = <Map>[];
    Completer<Object?>? standing;
    const channel = MethodChannel('cn_alert');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) {
      standing?.complete(null);
      standing = null;
      final alert = call.arguments as Map;
      if (alert['actions'] == null) return null;
      alerts.add(alert);
      return (standing = Completer<Object?>()).future;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        null,
      ),
    );
    tester.widget<WebContentFrame>(find.byType(WebContentFrame))
      ..onLink!(
        Uri.parse('https://chat.example.com/view/opened-now/about.html'),
      )
      ..onLink!(Uri.parse('https://tides.example/b'));
    await tester.pumpAndSettle();
    expect(alerts.single['title'], l10n.mcpAppOpenLinkTitle);
    expect(
      alerts.single['message'],
      'https://chat.example.com/artifacts/$_card',
    );
    expect(standing, isNotNull);

    container.read(_session.notifier).next();
    await tester.pumpAndSettle();
    expect(standing, isNull);
    expect(find.byType(ArtifactPageView), findsNothing);
    expect(find.byType(MadeArtifacts), findsOneWidget);
    expect(find.text(l10n.artifactSaveFailed), findsNothing);
  }, variant: _iPhone);

  for (final sent in [false, true]) {
    testWidgets('a page that goes with the account says that a change '
        '${sent ? 'may not be' : 'is not'} saved', (tester) async {
      final l10n = await pump(tester, {_card: 'Gift card'});
      await tester.tap(find.text('Gift card'));
      await tester.pumpAndSettle();
      final receive = tester
          .widget<WebContentFrame>(find.byType(WebContentFrame))
          .channel!
          .receive;
      final holds = api.holds = Completer();
      final changes = [
        for (final id in [1, 2])
          receive('{"type":"set","id":$id,"key":"packed","value":$id}'),
      ];
      await tester.pumpAndSettle();
      if (sent) {
        await tester.tap(find.text(l10n.mcpAppToolCallAllow));
        await tester.pumpAndSettle();
      }
      container.read(_session.notifier).next();
      for (var frame = 0; frame < 10; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(find.byType(ArtifactPageView), findsNothing);
      expect(
        find.text(
          sent ? l10n.artifactSaveUnknown : l10n.artifactSaveFailed,
        ),
        findsOneWidget,
      );
      holds.complete();
      await Future.wait(changes);
      expect(api.saved, [if (sent) ('packed', 1)]);
      await tester.pump(const Duration(seconds: 10));
      await tester.pumpAndSettle();
    }, variant: _iPhone);
  }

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

  testWidgets('a change is saved after a yes, asked for when no other question '
      'is open, and none once the page is closed', (tester) async {
    final l10n = await pump(tester, {_card: 'Gift card'});
    await tester.tap(find.text('Gift card'));
    await tester.pumpAndSettle();
    final frame = tester.widget<WebContentFrame>(find.byType(WebContentFrame));
    Future<List<String>> change(int id) => frame.channel!.receive(
      '{"type":"set","id":$id,"key":"packed","value":$id}',
    );
    final question = l10n.artifactSaveTitle('Gift card 2');

    frame.onLink!(Uri.parse('https://tides.example/a'));
    final first = change(1);
    await tester.pumpAndSettle();
    expect(find.text(question), findsNothing);
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();
    expect(find.text(question), findsOneWidget);
    expect(api.saved, isEmpty);
    await tester.tap(find.text(l10n.mcpAppToolCallAllow));
    await tester.pumpAndSettle();
    expect(await first, contains('{"type":"result","id":1,"value":null}'));
    await change(2);
    expect(api.saved, [('packed', 1), ('packed', 2)]);

    await tester.tap(find.text(l10n.close));
    await tester.pumpAndSettle();
    expect(await change(3), isEmpty);
    expect(api.saved, hasLength(2));
  }, variant: _iPhone);

  for (final (way, leave) in <(String, Future<void> Function(WidgetTester))>[
    ('Close', (tester) => tester.tap(find.text('Close'))),
    ('Back', (tester) => tester.binding.handlePopRoute()),
  ]) {
    testWidgets('after $way no change that waits is sent, while the page moves '
        'out either', (tester) async {
      final l10n = await pump(tester, {_card: 'Gift card'});
      await tester.tap(find.text('Gift card'));
      await tester.pumpAndSettle();
      final receive = tester
          .widget<WebContentFrame>(find.byType(WebContentFrame))
          .channel!
          .receive;
      Future<List<String>> change(int id) =>
          receive('{"type":"set","id":$id,"key":"packed","value":$id}');
      final holds = api.holds = Completer();
      final sent = change(1);
      final waiting = change(2);
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.mcpAppToolCallAllow));
      await tester.pumpAndSettle();
      expect(api.saved, [('packed', 1)]);

      await leave(tester);
      await tester.pump(const Duration(milliseconds: 50));
      expect(find.byType(ArtifactPageView), findsOneWidget);
      holds.complete();
      await tester.pumpAndSettle();
      expect(find.byType(ArtifactPageView), findsNothing);
      expect(await sent, isEmpty);
      expect(await waiting, isEmpty);
      expect(api.saved, [('packed', 1)]);
    }, variant: _iPhone);
  }

  testWidgets('a page stays when its server is reached at another address, and '
      'goes with another server', (tester) async {
    final l10n = await pump(tester, {_card: 'Gift card'});
    await tester.tap(find.text('Gift card'));
    await tester.pumpAndSettle();
    final client = container.read(_client.notifier)
      ..now = _Server(workers, url: 'https://away.example');
    await tester.pumpAndSettle();
    tester.widget<WebContentFrame>(find.byType(WebContentFrame)).onLink!(
      Uri.parse('https://chat.example.com/view/opened-now/about.html'),
    );
    await tester.pumpAndSettle();
    expect(find.text('https://away.example/artifacts/$_card'), findsOneWidget);
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();

    client.now = _Server(workers, id: 's2');
    await tester.pumpAndSettle();
    expect(find.byType(ArtifactPageView), findsNothing);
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
