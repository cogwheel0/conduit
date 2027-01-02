import 'dart:async';

import 'package:conduit_core/providers/storage_providers.dart';
import 'package:conduit_core/features/direct_connections/models/direct_completion.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_content.dart';
import 'package:conduit_core/features/direct_connections/models/direct_mcp_server.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_providers.dart';
import 'package:conduit/features/direct_connections/views/direct_mcp_content_sheet.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:conduit/l10n/conduit_localizations.dart';
import 'package:conduit/shared/services/navigation_service.dart';
import 'package:conduit/shared/widgets/themed_sheets.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mcp_dart/mcp_dart.dart' as mcp;
import 'package:conduit/platform/flutter_secure_key_value_store.dart';

import '../../support/asks_before_closing.dart';
import '../../support/hint_whole.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  test('formats transparent prompt and resource insertions', () {
    final prompt = formatDirectMcpPromptInsertion(
      heading: 'MCP prompt from Local: Explain',
      preview: DirectMcpPromptPreview(
        messages: const [
          DirectMcpPromptMessage(role: 'system', text: 'Be concise.'),
          DirectMcpPromptMessage(role: 'user', text: 'Explain MCP.'),
          DirectMcpPromptMessage(role: 'assistant', text: 'A protocol.'),
        ],
      ),
      roleLabel: (role) => switch (role) {
        'system' => 'System',
        'assistant' => 'Assistant',
        _ => 'User',
      },
    );
    final resource = formatDirectMcpResourceInsertion(
      heading: 'MCP resource from Local: file:///notes.txt',
      preview: const DirectMcpResourcePreview(text: 'Exact text.'),
    );

    expect(prompt, contains('System:\nBe concise.'));
    expect(prompt, contains('User:\nExplain MCP.'));
    expect(prompt, contains('Assistant:\nA protocol.'));
    expect(resource, endsWith('file:///notes.txt\n\nExact text.'));
  });

  testWidgets(
    'browses, validates, previews, refreshes, and explicitly inserts',
    (tester) async {
      var inventoryLoads = 0;
      final container = await _container(
        inventoryLoader: (server) async {
          inventoryLoads++;
          if (server.id == 'second') throw StateError('fixture failure');
          return _inventory(server);
        },
        promptLoader: (server, prompt, arguments, signal) async {
          return DirectMcpPromptPreview(
            messages: [
              DirectMcpPromptMessage(
                role: 'user',
                text: 'Explain ${arguments['topic']}',
              ),
            ],
          );
        },
        resourceLoader: (server, resource, signal) async =>
            const DirectMcpResourcePreview(text: 'Exact local text.'),
      );
      addTearDown(container.dispose);
      await _pumpHost(tester, container);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(
        find.bySemanticsLabel('Search prompts and resources'),
        findsWidgets,
      );
      expect(
        find.byKey(const Key('direct-mcp-prompt-explain')),
        findsOneWidget,
      );
      expect(
        find.byKey(const Key('direct-mcp-resource-file:///notes.txt')),
        findsOneWidget,
      );

      await tester.tap(find.byKey(const Key('direct-mcp-content-refresh')));
      await tester.pumpAndSettle();
      expect(inventoryLoads, 2);

      await tester.enterText(
        find.byKey(const Key('direct-mcp-content-search')),
        'notes',
      );
      await tester.pump();
      expect(find.byKey(const Key('direct-mcp-prompt-explain')), findsNothing);
      expect(
        find.byKey(const Key('direct-mcp-resource-file:///notes.txt')),
        findsOneWidget,
      );
      await tester.enterText(
        find.byKey(const Key('direct-mcp-content-search')),
        '',
      );
      await tester.pump();

      await tester.tap(find.text('First'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Second').last);
      await tester.pumpAndSettle();
      expect(
        find.text('Could not load content from this MCP server.'),
        findsOneWidget,
      );
      await tester.tap(find.text('Second'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('First').last);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      await tester.tap(find.text('Continue'));
      await tester.pump();
      expect(find.text('Required field'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('direct-mcp-argument-topic')),
        '💥' * 4097,
      );
      await tester.tap(find.text('Continue'));
      await tester.pump();
      expect(find.text('This content is too large to insert.'), findsOneWidget);
      await tester.enterText(
        find.byKey(const Key('direct-mcp-argument-topic')),
        'local MCP',
      );
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();

      expect(find.textContaining('MCP prompt from First'), findsOneWidget);
      expect(find.textContaining('User:\nExplain local MCP'), findsOneWidget);
      expect(find.text('No insertion'), findsOneWidget);
      await tester.tap(find.byKey(const Key('direct-mcp-content-insert')));
      await tester.pumpAndSettle();
      expect(find.byType(DirectMcpContentSheet), findsNothing);
      expect(find.text('No insertion'), findsNothing);
      expect(find.textContaining('User:\nExplain local MCP'), findsOneWidget);

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(
        find.byKey(const Key('direct-mcp-resource-file:///notes.txt')),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('file:///notes.txt'), findsWidgets);
      expect(find.textContaining('Exact local text.'), findsOneWidget);
      await tester.tap(find.byKey(const Key('direct-mcp-content-insert')));
      await tester.pumpAndSettle();
      expect(find.byType(DirectMcpContentSheet), findsNothing);
      expect(find.textContaining('Exact local text.'), findsOneWidget);
    },
  );

  testWidgets('at a large text size the fields show their hints whole', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(400, 1600)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final container = await _container(
      inventoryLoader: (server) async => _inventory(
        server,
        arguments: const [
          DirectMcpPromptArgument(
            name: 'topic',
            label: 'Topic',
            description: 'What to explain, in a few words',
            required: true,
          ),
        ],
      ),
      promptLoader: (server, prompt, arguments, signal) async =>
          DirectMcpPromptPreview(messages: const []),
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    final search = find.byKey(const Key('direct-mcp-content-search'));
    await expectHintWhole(tester, search, 'Search prompts and resources');
    await tester.enterText(search, '');
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pumpAndSettle();
    final topic = find.byKey(const Key('direct-mcp-argument-topic'));
    await expectHintWhole(tester, topic, 'What to explain, in a few words');
    expect(tester.takeException(), isNull);
  });

  testWidgets('closes for a tapped notification, unless words were typed for '
      'a prompt or it was made with them', (tester) async {
    final container = await _container(
      inventoryLoader: (server) async => _inventory(server),
      promptLoader: (server, prompt, arguments, signal) async =>
          DirectMcpPromptPreview(
            messages: [
              DirectMcpPromptMessage(
                role: 'user',
                text: 'Explain ${arguments['topic']}',
              ),
            ],
          ),
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pumpAndSettle();
    final topic = find.byKey(const Key('direct-mcp-argument-topic'));
    await tester.enterText(topic, 'tides');
    expect(NavigationService.closeOverChat(), isFalse);

    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Explain tides'), findsOneWidget);
    expect(NavigationService.closeOverChat(), isFalse);

    await tester.tap(find.text('Back'));
    await tester.pumpAndSettle();
    expect(
      find.descendant(of: topic, matching: find.text('tides')),
      findsOneWidget,
    );
    expect(NavigationService.closeOverChat(), isFalse);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(DirectMcpContentSheet), findsNothing);
  });

  testWidgets("asks before a prompt's arguments are thrown away, and only then", (
    tester,
  ) async {
    final made = Completer<DirectMcpPromptPreview>();
    final container = await _container(
      inventoryLoader: (server) async => _inventory(server),
      promptLoader: (server, prompt, arguments, signal) => made.future,
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    final sheet = find.byType(DirectMcpContentSheet);
    final topic = find.byKey(const Key('direct-mcp-argument-topic'));
    Future<void> arguments() async {
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
      await tester.pumpAndSettle();
    }

    await arguments();
    await tester.enterText(topic, 'tides');
    await tester.pump();
    await expectSheetAsks(tester, sheet, beside: false);

    // Sent off, they are in the preview that loads, and then in the one shown.
    await arguments();
    await tester.enterText(topic, 'tides');
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.flingFrom(
      tester.getRect(sheet).topCenter + const Offset(0, 12),
      const Offset(0, 500),
      1500,
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));
    await tester.tap(find.text('Keep Editing'));
    made.complete(DirectMcpPromptPreview(messages: const []));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('direct-mcp-content-insert')), findsOneWidget);
    await expectSheetAsks(tester, sheet, beside: false);

    await arguments();
    await tester.enterText(topic, 'tides');
    await tester.enterText(topic, '');
    await tester.pump();
    await tester.tap(find.byType(SheetCloseButton));
    await tester.pumpAndSettle();
    expect(sheet, findsNothing);
  });

  testWidgets("a prompt's arguments are there again when the server fails, the "
      'prompt is too large or its load is cancelled', (tester) async {
    final sent = <Map<String, String>>[];
    final answers = <Completer<DirectMcpPromptPreview>>[];
    final container = await _container(
      inventoryLoader: (server) async => _inventory(server),
      promptLoader: (server, prompt, arguments, signal) {
        sent.add(arguments);
        answers.add(Completer());
        return answers.last.future;
      },
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pumpAndSettle();
    final topic = find.byKey(const Key('direct-mcp-argument-topic'));
    final filledIn = find.descendant(of: topic, matching: find.text('tides'));
    await tester.enterText(topic, 'tides');
    DirectMcpPromptPreview says(String text) => DirectMcpPromptPreview(
      messages: [DirectMcpPromptMessage(role: 'user', text: text)],
    );

    for (final (answer, why) in <(FutureOr<void> Function(), String?)>[
      (
        () => answers.last.completeError(StateError('down')),
        'Could not load this MCP content. Try again.',
      ),
      (
        () => answers.last.complete(says('x' * 1000000)),
        'This content is too large to insert.',
      ),
      (
        () => tester.tap(find.byKey(const Key('direct-mcp-content-cancel'))),
        null,
      ),
    ]) {
      await tester.tap(find.text('Continue'));
      await tester.pump();
      expect(topic, findsNothing);
      await answer();
      await tester.pumpAndSettle();
      expect(filledIn, findsOneWidget);
      if (why != null) expect(find.text(why), findsOneWidget);
    }

    await tester.tap(find.text('Continue'));
    await tester.pump();
    answers.last.complete(says('Explain tides'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Explain tides'), findsOneWidget);
    expect(sent, List.filled(4, {'topic': 'tides'}));
    await tester.tap(find.byKey(const Key('direct-mcp-content-insert')));
    await tester.pumpAndSettle();
    expect(find.byType(DirectMcpContentSheet), findsNothing);
  });

  for (final (how, refreshes) in [('Refresh', true), ('the refusal', false)]) {
    testWidgets('a prompt that changed on its server is taken as it is now by '
        '$how, with what was typed', (tester) async {
      var version = 1;
      DirectMcpPromptSummary? prompt(DirectMcpServer server) => switch (version) {
        1 => _inventory(server).prompts.single,
        2 => DirectMcpPromptSummary(
          name: 'explain',
          displayName: 'Explain',
          description: '',
          arguments: const [
            DirectMcpPromptArgument(
              name: 'topic',
              label: 'Topic',
              description: '',
              required: true,
            ),
            DirectMcpPromptArgument(
              name: 'tone',
              label: 'Tone',
              description: '',
              required: false,
            ),
          ],
          inventoryIdentity: 'explain-2',
        ),
        _ => null,
      };
      final sent = <Map<String, String>>[];
      final container = await _container(
        inventoryLoader: (server) async => DirectMcpContentInventory(
          serverId: server.id,
          serverName: server.name,
          prompts: [?prompt(server)],
          resources: const [],
        ),
        promptLoader: (server, selected, arguments, signal) async {
          if (selected.inventoryIdentity != prompt(server)?.inventoryIdentity) {
            throw const DirectProviderException(
              'This MCP prompt changed.',
              reason: DirectProviderFailureReason.changed,
            );
          }
          sent.add(arguments);
          return DirectMcpPromptPreview(
            messages: [
              DirectMcpPromptMessage(
                role: 'user',
                text: 'Explain ${arguments['topic']}',
              ),
            ],
          );
        },
        resourceLoader: (server, resource, signal) async =>
            const DirectMcpResourcePreview(text: ''),
      );
      addTearDown(container.dispose);
      await _pumpHost(tester, container);
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
      await tester.pumpAndSettle();
      final topic = find.byKey(const Key('direct-mcp-argument-topic'));
      final tone = find.byKey(const Key('direct-mcp-argument-tone'));
      await tester.enterText(topic, 'tides');
      Future<void> readAgain() async {
        await tester.tap(
          refreshes
              ? find.byKey(const Key('direct-mcp-content-refresh'))
              : find.text('Continue'),
        );
        await tester.pumpAndSettle();
      }

      version = 2;
      await readAgain();
      expect(
        find.text('This prompt changed on the server. Check it, then continue.'),
        findsOneWidget,
      );
      expect(find.textContaining('choose it again'), findsNothing);
      expect(
        find.descendant(of: topic, matching: find.text('tides')),
        findsOneWidget,
      );
      await tester.enterText(tone, 'dry');
      await tester.tap(find.text('Continue'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Explain tides'), findsOneWidget);
      expect(sent, [
        {'topic': 'tides', 'tone': 'dry'},
      ]);
      await tester.tap(find.text('Back'));
      await tester.pumpAndSettle();

      version = 3;
      await readAgain();
      expect(topic, findsNothing);
      expect(
        find.byKey(const Key('direct-mcp-content-search')),
        findsOneWidget,
      );
      expect(
        find.text(
          'This item changed on the server. Refresh and choose it again.',
        ),
        findsOneWidget,
      );
      // Nothing typed is left to ask about.
      expect(NavigationService.closeOverChat(), isTrue);
      await tester.pumpAndSettle();
    });
  }

  testWidgets('closes without asking where the only argument with words is gone', (
    tester,
  ) async {
    var arguments = const ['topic', 'tone'];
    final container = await _container(
      inventoryLoader: (server) async => DirectMcpContentInventory(
        serverId: server.id,
        serverName: server.name,
        prompts: [
          DirectMcpPromptSummary(
            name: 'explain',
            displayName: 'Explain',
            description: '',
            arguments: [
              for (final name in arguments)
                DirectMcpPromptArgument(
                  name: name,
                  label: name,
                  description: '',
                  required: false,
                ),
            ],
            inventoryIdentity: arguments.join(),
          ),
        ],
        resources: const [],
      ),
      promptLoader: (server, prompt, arguments, signal) async =>
          DirectMcpPromptPreview(messages: const []),
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(const Key('direct-mcp-argument-tone')),
      'dry',
    );
    Future<void> refresh() async {
      await tester.tap(find.byKey(const Key('direct-mcp-content-refresh')));
      await tester.pumpAndSettle();
    }

    arguments = const ['topic'];
    await refresh();
    expect(NavigationService.closeOverChat(), isTrue);
    await tester.pumpAndSettle();
    expect(find.byType(DirectMcpContentSheet), findsNothing);
  });

  testWidgets('cancels a pending preview without inserting', (tester) async {
    final aborted = Completer<void>();
    final container = await _container(
      inventoryLoader: (server) async =>
          _inventory(server, arguments: const []),
      promptLoader: (server, prompt, arguments, signal) {
        final pending = Completer<DirectMcpPromptPreview>();
        signal.onAbort.first.then((_) {
          if (!aborted.isCompleted) aborted.complete();
          pending.completeError(mcp.AbortError());
        });
        return pending.future;
      },
      resourceLoader: (server, resource, signal) async =>
          const DirectMcpResourcePreview(text: ''),
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pump();
    expect(find.text('Loading MCP content…'), findsWidgets);
    await tester.tap(find.byKey(const Key('direct-mcp-content-cancel')));
    await tester.pumpAndSettle();

    await aborted.future.timeout(const Duration(seconds: 2));
    expect(find.byKey(const Key('direct-mcp-prompt-explain')), findsOneWidget);
    expect(find.text('No insertion'), findsOneWidget);
  });

  testWidgets('starting another preview aborts the previous request', (
    tester,
  ) async {
    final firstAborted = Completer<void>();
    final container = await _container(
      inventoryLoader: (server) async =>
          _inventory(server, arguments: const []),
      promptLoader: (server, prompt, arguments, signal) {
        signal.onAbort.first.then((_) => firstAborted.complete());
        return Completer<DirectMcpPromptPreview>().future;
      },
      resourceLoader: (server, resource, signal) =>
          Completer<DirectMcpResourcePreview>().future,
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.tap(
      find.byKey(const Key('direct-mcp-resource-file:///notes.txt')),
    );
    await tester.pump();

    await firstAborted.future.timeout(const Duration(seconds: 2));
  });

  testWidgets('opening prompt arguments aborts an earlier preview', (
    tester,
  ) async {
    final resourceAborted = Completer<void>();
    final container = await _container(
      inventoryLoader: (server) async => _inventory(server),
      promptLoader: (server, prompt, arguments, signal) async =>
          DirectMcpPromptPreview(messages: const []),
      resourceLoader: (server, resource, signal) {
        signal.onAbort.first.then((_) => resourceAborted.complete());
        return Completer<DirectMcpResourcePreview>().future;
      },
    );
    addTearDown(container.dispose);
    await _pumpHost(tester, container);
    await tester.tap(find.text('Open'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.byKey(const Key('direct-mcp-resource-file:///notes.txt')),
    );
    await tester.tap(find.byKey(const Key('direct-mcp-prompt-explain')));
    await tester.pump();

    await resourceAborted.future.timeout(const Duration(seconds: 2));
    expect(find.byKey(const Key('direct-mcp-argument-topic')), findsOneWidget);
    expect(find.text('Continue'), findsOneWidget);
    expect(find.text('Loading MCP content…'), findsNothing);
  });
}

Future<ProviderContainer> _container({
  required DirectMcpContentInventoryLoader inventoryLoader,
  required DirectMcpPromptPreviewLoader promptLoader,
  required DirectMcpResourcePreviewLoader resourceLoader,
}) async {
  final storage = FlutterSecureKeyValueStore();
  final container = ProviderContainer(
    overrides: [
      secureStorageProvider.overrideWithValue(storage),
      directMcpContentInventoryLoaderProvider.overrideWithValue(
        inventoryLoader,
      ),
      directMcpPromptPreviewLoaderProvider.overrideWithValue(promptLoader),
      directMcpResourcePreviewLoaderProvider.overrideWithValue(resourceLoader),
    ],
  );
  final notifier = container.read(directMcpServersProvider.notifier);
  await notifier.upsert(
    DirectMcpServer(
      id: 'first',
      name: 'First',
      endpoint: 'https://first.example/mcp',
    ),
  );
  await notifier.upsert(
    DirectMcpServer(
      id: 'second',
      name: 'Second',
      endpoint: 'https://second.example/mcp',
    ),
  );
  return container;
}

DirectMcpContentInventory _inventory(
  DirectMcpServer server, {
  List<DirectMcpPromptArgument> arguments = const [
    DirectMcpPromptArgument(
      name: 'topic',
      label: 'Topic',
      description: 'What to explain',
      required: true,
    ),
  ],
}) => DirectMcpContentInventory(
  serverId: server.id,
  serverName: server.name,
  prompts: [
    DirectMcpPromptSummary(
      name: 'explain',
      displayName: 'Explain',
      description: 'Build an explanation.',
      arguments: arguments,
      inventoryIdentity: 'prompt-v1',
    ),
  ],
  resources: const [
    DirectMcpResourceSummary(
      uri: 'file:///notes.txt',
      displayName: 'Notes',
      description: 'Local notes',
      mimeType: 'text/plain',
      inventoryIdentity: 'resource-v1',
    ),
  ],
);

Future<void> _pumpHost(WidgetTester tester, ProviderContainer container) =>
    tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          navigatorKey: NavigationService.navigatorKey,
          localizationsDelegates: conduitLocalizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const _ContentHost(),
        ),
      ),
    );

class _ContentHost extends StatefulWidget {
  const _ContentHost();

  @override
  State<_ContentHost> createState() => _ContentHostState();
}

class _ContentHostState extends State<_ContentHost> {
  String? _result;

  @override
  Widget build(BuildContext context) => Scaffold(
    body: Column(
      children: [
        TextButton(
          onPressed: () async {
            final result = await DirectMcpContentSheet.show(context);
            if (mounted && result != null) setState(() => _result = result);
          },
          child: const Text('Open'),
        ),
        Text(_result ?? 'No insertion'),
      ],
    ),
  );
}
