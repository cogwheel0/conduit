part of 'composer_overflow_items_test.dart';

void _nativePersonalConnectionTests() {
  final l10n = AppLocalizationsEn();
  const plainTool = Tool(id: 'tool-x', name: 'Plain tool');

  late FakeUserSettingsServer settings;
  late ApiService api;
  late ProviderContainer container;
  late WidgetRef ref;
  var takesNoOwn = false;

  Future<void> start(WidgetTester tester) async {
    takesNoOwn = false;
    // Both accounts own a tool server keyed `alpha` and a terminal at the same
    // URL, so only the owner tells a stale tap from a current one.
    settings = FakeUserSettingsServer(const <String, dynamic>{})
      ..addAccount('token-a', <String, dynamic>{
        'ui': <String, dynamic>{
          'toolServers': _accountATools(),
          'terminalServers': <dynamic>[
            _terminalEntry(_boxUrl, 'Build box'),
            _terminalEntry(_labUrl, 'Lab'),
          ],
        },
      })
      ..addAccount('token-b', <String, dynamic>{
        'ui': <String, dynamic>{
          'toolServers': <dynamic>[_toolServer('B alpha', id: 'alpha')],
          'terminalServers': <dynamic>[_terminalEntry(_boxUrl, 'Build box')],
        },
      });
    // The service queues its settings writes on a future made at construction,
    // so it is built on the real clock the requests run on.
    api = (await tester.runAsync(
      () async => ApiService(
        serverConfig: _server,
        workerManager: WorkerManager(),
        authToken: 'token-a',
      ),
    ))!;
    api.dio.httpClientAdapter = settings;
    container = ProviderContainer(
      overrides: [
        personalConnectionsSessionProvider.overrideWith((ref) {
          final epoch = ref.watch(_accountEpoch);
          return PersonalConnectionsSession(
            api: api,
            authSnapshot: api.captureAuthSnapshot(),
            accountName: epoch == 0 ? 'A' : 'B',
            isCurrent: () => ref.mounted && ref.read(_accountEpoch) == epoch,
          );
        }),
        ownConnectionsRemovedProvider.overrideWith((ref) => takesNoOwn),
        terminalServiceProvider.overrideWith((ref) {
          ref.watch(_accountEpoch);
          return TerminalService(api);
        }),
        terminalAvailableServersProvider.overrideWith((ref) async {
          final epoch = ref.watch(_accountEpoch);
          return <TerminalServerInfo>[
            _terminal(_boxUrl, 'Build box'),
            if (epoch == 0) _terminal(_labUrl, 'Lab'),
          ];
        }),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: Consumer(
          builder: (context, widgetRef, child) {
            ref = widgetRef;
            return const SizedBox.shrink();
          },
        ),
      ),
    );
  }

  /// The connections once the signed-in account's settings and terminals
  /// have resolved.
  Future<ComposerPersonalConnections> load(WidgetTester tester) async {
    final connections = await tester.runAsync(() async {
      await container.read(personalConnectionsProvider.future);
      await container.read(terminalAvailableServersProvider.future);
      return readComposerPersonalConnections(container.read);
    });
    return connections!;
  }

  /// The panel configuration for the account that is signed in now.
  List<IosKeyboardAttachmentActionConfig> panel({
    bool directMode = false,
    bool hermesMode = false,
  }) {
    return buildIosKeyboardAttachmentActions(
      l10n: l10n,
      attachmentAvailability: const ComposerOverflowAttachmentAvailability(),
      hermesMode: hermesMode,
      directMode: directMode,
      webSearchAvailable: false,
      webSearchEnabled: false,
      imageGenerationAvailable: false,
      imageGenerationEnabled: false,
      availableTools: const [plainTool],
      selectedToolIds: container.read(selectedToolIdsProvider),
      availableFilters: const [],
      selectedFilterIds: const [],
      connections: readComposerPersonalConnections(container.read),
    );
  }

  String idOf(List<IosKeyboardAttachmentActionConfig> actions, String label) =>
      actions.singleWhere((action) => action.label == label).id;

  List<String> toolLabels(List<IosKeyboardAttachmentActionConfig> actions) => [
    for (final action in actions)
      if (action.section == 'tools') action.label,
  ];

  Set<String> selectedLabels(List<IosKeyboardAttachmentActionConfig> actions) =>
      <String>{
        for (final action in actions)
          if (action.selected) action.label,
      };

  /// A tap as the iOS panel sends it: through the Pigeon channel into the
  /// bridge, then applied the way the composer applies it.
  Future<void> tap(
    WidgetTester tester,
    String id, {
    required ComposerConnectionsOwner opened,
  }) async {
    await tester.runAsync(() async {
      final bridge = IosKeyboardAttachmentBridge.instance;
      final received = bridge.events.first;
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'dev.flutter.pigeon.conduit.NativeKeyboardAttachmentFlutterApi.onAction',
        NativeKeyboardAttachmentFlutterApi.pigeonChannelCodec.encodeMessage(
          <Object?>[PlatformKeyboardAttachmentActionEvent(id: id)],
        ),
        (_) {},
      );
      final event = await received as IosKeyboardAttachmentAction;
      expect(event.id, id);
      expect(isComposerConnectionAction(event.id), isTrue);
      await toggleComposerConnectionSelection(ref, event.id, opened: opened);
    });
  }

  testWidgets('tools panel offers usable personal connections and no secrets', (
    tester,
  ) async {
    await start(tester);
    await load(tester);
    final actions = panel();

    // The switched-off server is not offered; the others follow the ordinary
    // tools, in the tools section the native panel already renders.
    expect(toolLabels(actions), [
      'Plain tool',
      'Alpha',
      'Bare',
      'Other',
      'Build box',
      'Lab',
    ]);
    expect(selectedLabels(actions), isEmpty);
    for (final action in actions) {
      final text = '${action.id} ${action.subtitle}';
      expect(text, isNot(contains('secret')));
      expect(text, isNot(contains('token=')));
    }
    expect(
      actions.singleWhere((a) => a.label == 'Build box').subtitle,
      'box.example:8443/term',
    );

    // Direct and Hermes composers have no Open WebUI account behind them.
    for (final restricted in [
      panel(directMode: true),
      panel(hermesMode: true),
    ]) {
      expect(toolLabels(restricted), isNot(contains('Alpha')));
      expect(toolLabels(restricted), isNot(contains('Build box')));
    }
  });

  testWidgets('a server that takes no terminals of the account\'s own is offered '
      'none, nor is one ticked', (tester) async {
    await start(tester);
    await load(tester);
    container.read(selectedTerminalIdProvider.notifier).set(_boxUrl);
    expect(selectedLabels(panel()), {'Build box'});
    final opened = readComposerPersonalConnections(container.read).owner;
    final box = idOf(panel(), 'Build box');

    takesNoOwn = true;
    container.invalidate(ownConnectionsRemovedProvider);
    expect(toolLabels(panel()), isNot(contains('Build box')));
    expect(toolLabels(panel()), isNot(contains('Lab')));
    expect(selectedLabels(panel()), isEmpty);
    // A panel opened before says so still.
    await tap(tester, box, opened: opened);
    expect(container.read(selectedTerminalIdProvider), _boxUrl);
  });

  testWidgets('native taps select and clear a tool server and a terminal', (
    tester,
  ) async {
    await start(tester);
    container.read(selectedToolIdsProvider.notifier).set(['tool-x']);
    container.read(selectedFilterIdsProvider.notifier).set(['filter-1']);
    final connections = await load(tester);
    final opened = connections.owner;

    await tap(tester, idOf(panel(), 'Alpha'), opened: opened);
    expect(container.read(selectedToolIdsProvider), [
      'tool-x',
      'direct_server:alpha',
    ]);
    expect(selectedLabels(panel()), {'Plain tool', 'Alpha'});

    await tap(tester, idOf(panel(), 'Alpha'), opened: opened);
    expect(container.read(selectedToolIdsProvider), ['tool-x']);
    expect(container.read(selectedFilterIdsProvider), ['filter-1']);

    await tap(tester, idOf(panel(), 'Build box'), opened: opened);
    expect(container.read(selectedTerminalIdProvider), _boxUrl);
    // One terminal at a time: Lab replaces Build box, and the saved terminal
    // flags follow.
    await tap(tester, idOf(panel(), 'Lab'), opened: opened);
    expect(container.read(selectedTerminalIdProvider), _labUrl);
    expect(selectedLabels(panel()), {'Plain tool', 'Lab'});
    final saved =
        (settings.settingsOf('token-a')['ui'] as Map)['terminalServers']
            as List;
    expect([for (final t in saved) (t as Map)['enabled']], [false, true]);

    await tap(tester, idOf(panel(), 'Lab'), opened: opened);
    expect(container.read(selectedTerminalIdProvider), isNull);
  });

  final staleTools = <String, void Function(List<dynamic> tools)>{
    'switched off': (tools) =>
        (tools[0] as Map)['config'] = <String, dynamic>{'enable': false},
    'removed': (tools) => tools.removeAt(0),
  };
  for (final entry in staleTools.entries) {
    testWidgets('a tool server ${entry.key} after the panel opened is not '
        'selected', (tester) async {
      await start(tester);
      final connections = await load(tester);
      final alpha = idOf(panel(), 'Alpha');

      final ui = settings.settingsOf('token-a')['ui'] as Map;
      entry.value(ui['toolServers'] as List);
      container.invalidate(personalConnectionsProvider);
      await load(tester);

      await tap(tester, alpha, opened: connections.owner);
      expect(container.read(selectedToolIdsProvider), isEmpty);
    });
  }

  testWidgets('a keyless tool server that changed is not selected, one that '
      'moved is', (tester) async {
    await start(tester);
    final connections = await load(tester);
    final bare = idOf(panel(), 'Bare');
    final other = idOf(panel(), 'Other');

    // Bare points somewhere else now; its old id names no entry.
    final ui = settings.settingsOf('token-a')['ui'] as Map;
    final tools = ui['toolServers'] as List;
    (tools[2] as Map)['url'] = 'https://elsewhere.example';
    container.invalidate(personalConnectionsProvider);
    await load(tester);
    await tap(tester, bare, opened: connections.owner);
    expect(container.read(selectedToolIdsProvider), isEmpty);

    // Other moves up one place and is the same server there.
    tools
      ..clear()
      ..addAll(_accountATools());
    tools.insert(2, tools.removeAt(3));
    container.invalidate(personalConnectionsProvider);
    await load(tester);
    await tap(tester, other, opened: connections.owner);
    expect(selectedLabels(panel()), {'Other'});
  });

  testWidgets('a tap from the previous account selects nothing for the next', (
    tester,
  ) async {
    await start(tester);
    final connectionsA = await load(tester);
    final panelA = panel();
    final alphaA = idOf(panelA, 'Alpha');
    final boxA = idOf(panelA, 'Build box');
    final labA = idOf(panelA, 'Lab');

    api.updateAuthToken('token-b');
    container.read(_accountEpoch.notifier).bump();
    // While B's settings and terminals load, A's are not offered.
    // The read starts B's requests, so it runs on the real clock.
    final loading = await tester.runAsync(
      () async => readComposerPersonalConnections(container.read),
    );
    expect(loading!.toolServers, isEmpty);
    expect(loading.terminals, isEmpty);

    final connectionsB = await load(tester);
    expect(toolLabels(panel()), ['Plain tool', 'B alpha', 'Build box']);

    // B holds a server keyed `alpha` and a terminal at the same URL as A.
    for (final id in [alphaA, boxA, labA]) {
      await tap(tester, id, opened: connectionsA.owner);
    }
    expect(container.read(selectedToolIdsProvider), isEmpty);
    expect(container.read(selectedTerminalIdProvider), isNull);

    // A terminal B does not have is not selected even by a current panel.
    await tap(tester, labA, opened: connectionsB.owner);
    expect(container.read(selectedTerminalIdProvider), isNull);

    // The same taps from B's own panel go through.
    final panelB = panel();
    await tap(tester, idOf(panelB, 'B alpha'), opened: connectionsB.owner);
    await tap(tester, idOf(panelB, 'Build box'), opened: connectionsB.owner);
    expect(container.read(selectedToolIdsProvider), ['direct_server:alpha']);
    expect(container.read(selectedTerminalIdProvider), _boxUrl);
  });
}

/// The account identity the selection is tied to, without a real session.
final _signedOut = [
  openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
  currentUserProvider2.overrideWithValue(null),
  apiServiceProvider.overrideWithValue(null),
];

final class _SeededModel extends SelectedModel {
  _SeededModel(this.model);

  final Model model;

  @override
  Model build() => model;
}

final class _Settings extends AppSettingsNotifier {
  _Settings(this.settings);

  final AppSettings settings;

  @override
  AppSettings build() => settings;
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'server',
          name: 'Server',
          url: 'https://example.com',
        ),
        workerManager: WorkerManager(),
      );

  @override
  Future<Map<String, dynamic>> getUserSettings({Object? authSnapshot}) async =>
      const <String, dynamic>{};
}

/// The tools the device kept, and nothing else.
final class _KeptTools implements OptimizedStorageService {
  _KeptTools(this.tools);

  final List<Tool> tools;

  @override
  Future<List<Tool>> getLocalTools() async => tools;

  @override
  Future<bool> getReviewerMode() async => false;

  @override
  Object? noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

final class _Unreachable extends ToolsService {
  _Unreachable(super.api);

  @override
  Future<List<Tool>> getTools() async => throw StateError('unreachable');
}

final class _NoTools extends ToolsList {
  @override
  Future<List<Tool>> build() async => const <Tool>[];
}

/// The interpreter block a test can change after the composer is built.
final _block = NotifierProvider<_BlockHolder, CodeInterpreterBlock?>(
  () => _BlockHolder(null),
);

class _BlockHolder extends Notifier<CodeInterpreterBlock?> {
  _BlockHolder(this._initial);

  final CodeInterpreterBlock? _initial;

  @override
  CodeInterpreterBlock? build() => _initial;

  set block(CodeInterpreterBlock? value) => state = value;
}
