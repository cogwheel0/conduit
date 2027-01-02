import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/terminal/controllers/terminal_browser_controller.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_controller_gateways.dart';
import 'package:conduit_core/features/terminal/controllers/terminal_coordinator.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_api_client.dart'
    show syncApiClientProvider;
import 'package:mocktail/mocktail.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'fake_events_channel.dart';
import 'fake_terminal_screen.dart';

void main() {
  setUpAll(() {
    registerFallbackValue(
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'any',
        baseUrl: Uri.parse('https://example.test'),
      ),
    );
  });

  final box = TerminalServerInfo(
    kind: TerminalServerKind.system,
    selectionId: 'system:box',
    baseUrl: Uri.parse('https://example.test'),
  );

  /// The terminal's service with one version of the server's settings.
  _Service service(String host) {
    final service = _Service();
    when(service.getAvailableServers).thenAnswer((_) async => [box]);
    when(
      () => service.getFeatures(
        box,
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const TerminalServerFeatures(events: true));
    when(
      () => service.getCwd(box, sessionScopeId: any(named: 'sessionScopeId')),
    ).thenAnswer((_) async => '/work');
    when(
      () => service.listFiles(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const []);
    when(
      () => service.getListeningPorts(
        box,
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async => const []);
    when(() => service.authTokenForServer(box)).thenReturn('token of $host');
    when(() => service.buildEventsWebSocketUri(box))
        .thenReturn(Uri.parse('wss://$host/events'));
    return service;
  }

  late _Service before;
  late _Service after;
  late List<(Uri, TerminalService, FakeEventsChannel)> opened;

  /// The terminal open with the settings of [before].
  late TerminalCoordinator<FakeTerminalScreen> terminal;
  late bool Function(TerminalService service) inUse;
  Future<void> endShell(TerminalShellsPage page, String id) =>
      terminal.endShell(page, id, isCurrent: () => inUse(page.service));
  late List<TerminalBrowserFailure> told;
  TerminalCoordinator<FakeTerminalScreen> openPage(
    ProviderContainer container,
  ) {
    final coordinator = TerminalCoordinator<FakeTerminalScreen>(
      read: container.read,
      listen: container.listen,
      screen: FakeTerminalScreen(),
      isActive: () => true,
      disconnectedLabel: () => 'Disconnected',
      shellGoesOnLabel: () => 'Still running',
      onBrowserFailure: (failure) => told.add(failure),
      onContextFailure: (_) {},
      platformGateway: _Platform(),
    )..start();
    addTearDown(coordinator.dispose);
    return coordinator;
  }

  ProviderContainer openTerminal({bool autoConnect = false}) {
    told = [];
    PreferencesStore.debugOverride(InMemoryKeyValueStore());
    addTearDown(PreferencesStore.debugReset);
    before = service('before.test');
    after = service('after.test');
    opened = [];
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWithValue(null),
        syncApiClientProvider.overrideWithValue(null),
        terminalServiceProvider.overrideWith((ref) => ref.watch(_current)),
        _current.overrideWith(() => _Current(before)),
        selectedTerminalIdProvider.overrideWith(_Box.new),
        systemTerminalLiveFeaturesProvider.overrideWithValue(true),
        systemTerminalBrowserFramesProvider.overrideWithValue(false),
        terminalAutoConnectProvider.overrideWithValue(autoConnect),
        terminalChannelConnectorProvider.overrideWithValue((
          uri, {
          required kind,
          required service,
        }) {
          final channel = FakeEventsChannel();
          opened.add((uri, service, channel));
          return channel;
        }),
      ],
      retry: (_, _) => null,
    );
    addTearDown(container.dispose);
    inUse = (service) =>
        identical(container.read(terminalServiceProvider), service);
    terminal = openPage(container);
    return container;
  }

  test('a file a model shows is asked for by its exact name', () async {
    final container = openTerminal();
    final events = container.read(terminalDisplayFileProvider.notifier);
    events.handleEvent('terminal:display_file', {'path': '/work/notes.txt '});
    check(container.read(terminalDisplayFileProvider)?.path)
        .equals('/work/notes.txt ');
    events.handleEvent('terminal:display_file', {'path': ' '});
    check(container.read(terminalDisplayFileProvider)?.path)
        .equals('/work/notes.txt ');
  });

  test('opening another chat, which has a terminal of its own, reads each '
      'thing of it once', () async {
    final container = openTerminal();
    final bench = TerminalServerInfo(
      kind: TerminalServerKind.system,
      selectionId: 'system:bench',
      baseUrl: Uri.parse('https://example.test'),
    );
    when(before.getAvailableServers).thenAnswer((_) async => [box, bench]);
    final features = <(String, String?)>[];
    when(
      () => before.getFeatures(
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((call) async {
      final server = call.positionalArguments.first as TerminalServerInfo;
      features.add((
        server.selectionId,
        call.namedArguments[#sessionScopeId] as String?,
      ));
      return const TerminalServerFeatures();
    });
    await pumpEventQueue();
    clearInteractions(before);
    features.clear();

    container.read(selectedTerminalIdProvider.notifier).set('system:bench');
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'chat-2',
            title: 'Bench',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
    await pumpEventQueue();

    check(container.read(terminalSelectedServerProvider).value?.selectionId)
        .equals('system:bench');
    verify(before.getAvailableServers).called(1);
    check(features).deepEquals([('system:bench', 'chat-2')]);
  });

  test('a shell the server lists for nobody here is neither opened nor ended, '
      'and one of another chat is ended as such', () async {
    final container = openTerminal();
    var live = const ['s-1'];
    when(
      () => before.scopeOfShell(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((call) async {
      final id = call.positionalArguments[1];
      if (id == "another chat's") return 'chat-2';
      return live.contains(id)
          ? call.namedArguments[#sessionScopeId] as String
          : null;
    });
    when(
      () => before.endShell(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
        elsewhere: any(named: 'elsewhere'),
      ),
    ).thenAnswer((_) async {});
    Future<void> end(String id, {bool elsewhere = false}) => before.endShell(
      box,
      id,
      sessionScopeId: any(named: 'sessionScopeId'),
      elsewhere: elsewhere,
    );
    await pumpEventQueue();
    final page = terminal.shellsPage!;

    await endShell(page, "somebody else's");
    verifyNever(() => end(any()));
    await endShell(page, 's-1');
    verify(() => end('s-1')).called(1);
    await endShell(page, "another chat's");
    verify(() => end("another chat's", elsewhere: true)).called(1);

    // The one chosen is shown, or none; Disconnect says that this very one
    // goes on, where the server keeps it.
    when(() => before.buildWebSocketUri(box, any())).thenAnswer(
      (call) => Uri.parse('wss://before.test/${call.positionalArguments[1]}'),
    );
    check(await terminal.openShell(page, 'ended')).isFalse();
    verifyNever(() => before.buildWebSocketUri(box, any()));
    for (final (runs, keeps, says) in [
      ('s-1', true, true),
      ('s-2', true, false),
      ('s-1', false, false),
    ]) {
      live = const ['s-1'];
      final shown = terminal.openShell(page, 's-1');
      await pumpEventQueue();
      final (uri, _, channel) = opened.last;
      check(uri.path).equals('/s-1');
      if (keeps) {
        channel
          ..receive('{"type":"output","start":0,"end":2}')
          ..receive('hi');
      } else {
        channel.closeFromServer(4009);
      }
      check(await shown).equals(keeps);
      live = [runs];
      terminal.screen.clear();
      await terminal.disconnect();
      check(terminal.screen.written.toString().contains('[Still running]'))
          .equals(says);
    }
    clearInteractions(before);

    // Another account's service: the page is another.
    container.read(_current.notifier).set(after);
    await pumpEventQueue();
    check(terminal.shellsPage).not((it) => it.equals(page));
    await endShell(page, 's-1');
    await terminal.openShell(page, 's-1');
    verifyNever(() => end(any()));
    verifyNever(() => before.buildWebSocketUri(box, any()));
  });

  test('a shell being ended is in no list, and is back where that is refused, '
      'unless it ended by itself', () async {
    final container = openTerminal();
    var live = ['s-1', 's-2'];
    when(
      () => before.scopeOfShell(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer(
      (call) async => live.contains(call.positionalArguments[1])
          ? call.namedArguments[#sessionScopeId] as String
          : null,
    );
    Completer<void>? held;
    when(
      () => before.runningShellsByPage(
        box,
        sessionScopeId: any(named: 'sessionScopeId'),
      ),
    ).thenAnswer((_) async {
      final now = [for (final id in live) TerminalLiveShell(id: id)];
      await held?.future;
      return (now, const <TerminalLiveShell>[]);
    });
    var answer = Completer<void>();
    when(
      () => before.endShell(
        box,
        any(),
        sessionScopeId: any(named: 'sessionScopeId'),
        elsewhere: any(named: 'elsewhere'),
      ),
    ).thenAnswer((_) => answer.future);
    await pumpEventQueue();
    final page = terminal.shellsPage!;
    Future<List<String>> listed() async => [
      for (final shell in await terminal.listShells(page)) shell.shell.id,
    ];

    final refused = endShell(page, 's-1');
    check(await listed()).deepEquals(['s-2']);
    answer.completeError(StateError('refused'));
    await check(refused).throws<StateError>();
    check(await listed()).deepEquals(['s-1', 's-2']);

    answer = Completer<void>();
    final byItself = endShell(page, 's-1');
    await pumpEventQueue();
    live = ['s-2'];
    answer.completeError(StateError('not found'));
    await byItself;

    // A list from before its end comes after it.
    answer = Completer<void>();
    final late = held = Completer<void>();
    final list = listed();
    final ending = endShell(page, 's-2');
    // Left for another chat of the account: it ends all the same.
    container
        .read(activeConversationProvider.notifier)
        .set(
          Conversation(
            id: 'chat-2',
            title: 'Bench',
            createdAt: DateTime(2026),
            updatedAt: DateTime(2026),
          ),
        );
    live = [];
    answer.complete();
    await ending;
    late.complete();
    check(await list).isEmpty();
    verify(
      () => before.endShell(
        box,
        's-2',
        sessionScopeId: any(named: 'sessionScopeId'),
        elsewhere: false,
      ),
    ).called(1);
  });

  for (final switched in [false, true]) {
    test('a shell whose tab is closed meanwhile is '
        '${switched ? 'not ended for the next account' : 'ended'}', () async {
      final container = openTerminal();
      final asked = Completer<void>();
      when(
        () => before.scopeOfShell(
          box,
          any(),
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer((call) async {
        await asked.future;
        return call.namedArguments[#sessionScopeId] as String;
      });
      final sent = <String>[];
      when(
        () => before.endShell(
          box,
          any(),
          sessionScopeId: any(named: 'sessionScopeId'),
          elsewhere: any(named: 'elsewhere'),
        ),
      ).thenAnswer((call) async {
        sent.add(call.positionalArguments[1] as String);
      });
      await pumpEventQueue();
      final ending = endShell(terminal.shellsPage!, 's-1');
      terminal.dispose();
      if (switched) container.read(_current.notifier).set(after);
      asked.complete();
      await ending;
      check(sent).deepEquals([if (!switched) 's-1']);
    });
  }

  test(
    'live updates go on with the server\'s settings as they are now',
    () async {
      final container = openTerminal();
      await pumpEventQueue();
      check(opened.map((o) => o.$1.host))
          .deepEquals(['before.test', 'before.test']);

      // The new settings are refused at first: nothing goes on with the old.
      when(after.getAvailableServers).thenThrow(StateError('refused'));
      container.read(_current.notifier).set(after);
      await pumpEventQueue();
      check(opened).length.equals(2);
      check(opened.map((o) => o.$3.sinkClosed)).deepEquals([true, true]);

      when(after.getAvailableServers).thenAnswer((_) async => [box]);
      container.invalidate(terminalAvailableServersProvider);
      await pumpEventQueue();
      check(opened).length.equals(4);
      for (final (uri, service, channel) in opened.skip(2)) {
        check(uri.host).equals('after.test');
        check(service).identicalTo(after);
        check(channel.sinkClosed).isFalse();
        check((channel.decodedSent.first! as Map)['token'])
            .equals('token of after.test');
      }
    },
  );

  for (final (what, listing) in [
    ('are being listed', () => Completer<List<TerminalServerInfo>>().future),
    ('can\'t be listed', () => throw StateError('refused')),
  ]) {
    test('a terminal still loading as the settings change starts none with the '
        'old ones while the terminals $what', () async {
      final container = openTerminal();
      final ports = Completer<List<TerminalListeningPort>>();
      when(
        () => before.getListeningPorts(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer((_) => ports.future);
      await pumpEventQueue();
      verify(
        () => before.getListeningPorts(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).called(1);

      when(after.getAvailableServers).thenAnswer((_) => listing());
      container.read(_current.notifier).set(after);
      await pumpEventQueue();
      ports.complete(const []);
      await pumpEventQueue();
      check(opened).isEmpty();
    });
  }

  group('a list', () {
    const file = TerminalFileEntry(
      name: 'tides.txt',
      path: '/work/tides.txt',
      isDirectory: false,
    );
    const port = TerminalListeningPort(port: 3000);
    late _Asked<List<TerminalFileEntry>> files;
    late _Asked<List<TerminalListeningPort>> ports;
    late ProviderContainer container;

    void bothAre(TerminalListState state) =>
        check((terminal.filesState, terminal.portsState))
            .equals((state, state));

    Future<void> open({bool autoConnect = false}) async {
      container = openTerminal(autoConnect: autoConnect);
      files = _Asked();
      ports = _Asked();
      when(
        () => before.listFiles(
          box,
          any(),
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer((_) => files());
      when(
        () => before.getListeningPorts(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer((_) => ports());
      when(() => before.updateDirectTerminalSelection(any()))
          .thenAnswer((_) async => {});
      await pumpEventQueue();
    }

    test(
      'cleared with its terminal is not taken for one that was read',
      () async {
        await open();
        await files.answer(0, [file]);
        await ports.answer(0, [port]);
        bothAre(TerminalListState.read);

        await container.read(terminalSelectionControllerProvider).select(box);
        await pumpEventQueue();
        // Once for the change of terminal, once as the page starts with it.
        await files.answerAll(2, null);
        await ports.answerAll(2, null);
        bothAre(TerminalListState.failed);
      },
    );

    test('is read anew by a page opened after another', () async {
      await open();
      await files.answer(0, [file]);
      await ports.answer(0, [port]);
      // The first page has asked more often than the next one will.
      for (var read = 0; read < 5; read++) {
        unawaited(terminal.reloadBrowser());
        await files.answer(0, [file]);
        await ports.answer(0, [port]);
      }
      terminal.dispose();
      terminal = openPage(container);
      await pumpEventQueue();
      await files.answer(0, const []);
      await ports.answer(0, const []);
      bothAre(TerminalListState.read);
      check(container.read(terminalEntriesProvider).items).isEmpty();
      check(container.read(terminalListeningPortsProvider).items).isEmpty();
    });

    test('is not undone by an older read that fails late', () async {
      await open();
      await files.answer(0, const []);
      await ports.answer(0, const []);

      // Two reads by hand: the newer is answered first.
      unawaited(terminal.reloadBrowser());
      unawaited(terminal.reloadBrowser());
      await files.answer(1, const []);
      await ports.answer(1, const []);
      await files.answer(0, null);
      await ports.answer(0, null);
      bothAre(TerminalListState.read);
      check(told).isEmpty();

      // One by hand, and then the terminal's own word of a change.
      unawaited(terminal.reloadBrowser());
      opened.first.$3.receive({'type': 'fs:change'});
      opened.last.$3.receive({'type': 'ports:change', 'ports': <Object>[]});
      await pumpEventQueue();
      await files.answer(1, const []);
      await files.answer(0, null);
      await ports.answer(0, null);
      bothAre(TerminalListState.read);
      check(told).isEmpty();
    });

    test('that fails while it is read again leaves the word to that read, but '
        'not for a folder that did not open', () async {
      await open();
      await files.answer(0, [file]);
      await ports.answer(0, const []);
      unawaited(terminal.navigateTo('/work/sea'));
      unawaited(terminal.reloadBrowser());
      await files.answer(0, null);
      check(told).deepEquals([TerminalBrowserFailure.open]);
      await files.answer(0, [file]);
      check(terminal.filesState).equals(TerminalListState.read);
    });
  });

  group('starting over', () {
    late _Asked<String> folder;
    late ProviderContainer container;

    /// The terminal did not answer as the page was opened.
    Future<void> open() async {
      container = openTerminal(autoConnect: true);
      folder = _Asked();
      when(
        () => before.getCwd(box, sessionScopeId: any(named: 'sessionScopeId')),
      ).thenAnswer((_) => folder());
      when(
        () => before.createSession(
          box,
          sessionScopeId: any(named: 'sessionScopeId'),
        ),
      ).thenAnswer(
        (_) async => const TerminalSessionInfo(
          serverSelectionId: 'system:box',
          sessionId: 'shell',
          sessionScopeId: 'scope',
        ),
      );
      when(() => before.buildWebSocketUri(box, 'shell'))
          .thenReturn(Uri.parse('wss://before.test/shell'));
      await pumpEventQueue();
      await folder.answerAll(1, null);
      check(terminal.filesState).equals(TerminalListState.failed);
    }

    int shells() => opened.where((o) => o.$1.path == '/shell').length;

    Future<void> retry([void Function()? meanwhile]) async {
      unawaited(terminal.reloadBrowser());
      await pumpEventQueue();
      meanwhile?.call();
      await pumpEventQueue();
      await folder.answer(0, '/work');
      check(terminal.filesState).equals(TerminalListState.read);
    }

    test('connects as the first start would have', () async {
      await open();
      await retry();
      check(shells()).equals(1);
      check(container.read(terminalCurrentPathProvider)).equals('/work/');
    });

    test('leaves a shell connected meanwhile alone', () async {
      await open();
      await retry(() => terminal.connect());
      check(shells()).equals(1);
      check(opened.where((o) => o.$1.path == '/shell').single.$3.sinkClosed)
          .isFalse();
    });

    for (final early in [true, false]) {
      test('opens no shell after Disconnect (${early ? 'before' : 'during'} '
          'it)', () async {
        await open();
        if (early) await terminal.disconnect();
        await retry(early ? null : () => terminal.disconnect());
        check(shells()).equals(0);
      });
    }

    void chatWrites() => container
        .read(terminalDisplayFileProvider.notifier)
        .handleEvent('terminal:write_file', {'path': '/notes/tides.txt'});
    void isIn(String path) =>
        check(container.read(terminalCurrentPathProvider)).equals(path);

    test(
      'is not what a chat does by writing a file, whose folder shows',
      () async {
        await open();
        chatWrites();
        await pumpEventQueue();
        check(terminal.filesState).equals(TerminalListState.read);
        isIn('/notes/');
        check(shells()).equals(0);

        // Retry goes on there, and has no other folder to ask for.
        unawaited(terminal.reloadBrowser());
        await pumpEventQueue();
        await folder.answerAll(0, null);
        isIn('/notes/');
        check(shells()).equals(1);
      },
    );

    for (final answer in ['/work', null]) {
      test('stays in the folder a chat wrote to meanwhile ($answer)', () async {
        await open();
        unawaited(terminal.reloadBrowser());
        await pumpEventQueue();
        chatWrites();
        await folder.answerAll(1, answer);
        isIn('/notes/');
        unawaited(terminal.reloadBrowser());
        await pumpEventQueue();
        await folder.answerAll(0, null);
        check(terminal.filesState).equals(TerminalListState.read);
        isIn('/notes/');
      });
    }

    test('stays in the folder the user went to', () async {
      await open();
      await terminal.navigateTo('/sea');
      unawaited(terminal.reloadBrowser());
      await pumpEventQueue();
      await folder.answerAll(0, null);
      isIn('/sea/');
    });

    test(
      'is still to come where nothing answers in the folder gone to',
      () async {
        await open();
        final lists = [
          () => before.listFiles(
            box,
            any(),
            sessionScopeId: any(named: 'sessionScopeId'),
          ),
          () => before.getListeningPorts(
            box,
            sessionScopeId: any(named: 'sessionScopeId'),
          ),
        ];
        for (final list in lists) {
          when(list).thenThrow(StateError('unreachable'));
        }
        chatWrites();
        await pumpEventQueue();
        await terminal.reloadBrowser();
        check(terminal.filesState).equals(TerminalListState.failed);
        check(shells()).equals(0);

        when(lists.first).thenAnswer((_) async => const <TerminalFileEntry>[]);
        when(lists.last)
            .thenAnswer((_) async => const <TerminalListeningPort>[]);
        await terminal.reloadBrowser();
        isIn('/notes/');
        check(shells()).equals(1);
      },
    );

    test(
      'leaves a shell alone that was asked for as the last one closes',
      () async {
        await open();
        await retry();
        final closes = Completer<void>();
        opened.singleWhere((o) => o.$1.path == '/shell').$3.closes =
            closes.future;
        terminal.activate();
        await pumpEventQueue();
        await terminal.connect();
        closes.complete();
        await pumpEventQueue();
        await folder.answerAll(1, '/work');
        check(shells()).equals(2);
        check(container.read(terminalConnectionStateProvider).isConnected)
            .isTrue();
      },
    );
  });
}

/// What the terminal is asked, answered when and as the test says.
final class _Asked<T> {
  final _waiting = <Completer<T>>[];

  Future<T> call() {
    _waiting.add(Completer<T>());
    return _waiting.last.future;
  }

  /// Answers the requests not answered yet, which are [expected] in number.
  Future<void> answerAll(int expected, T? value) async {
    check(_waiting).length.equals(expected);
    for (var i = 0; i < expected; i++) {
      await answer(0, value);
    }
  }

  /// Answers the request [index] of those not answered yet.
  Future<void> answer(int index, T? value) {
    final asked = _waiting.removeAt(index);
    value == null
        ? asked.completeError(StateError('unreachable'))
        : asked.complete(value);
    return pumpEventQueue();
  }
}

final class _Service extends Mock implements TerminalService {}

final class _Platform extends Mock implements TerminalBrowserPlatformGateway {}

final class _Box extends SelectedTerminalId {
  @override
  String? build() => 'system:box';
}

final _current = NotifierProvider<_Current, TerminalService?>(
  () => _Current(null),
);

final class _Current extends Notifier<TerminalService?> {
  _Current(this.initial);

  final TerminalService? initial;

  @override
  TerminalService? build() => initial;

  void set(TerminalService? service) => state = service;
}
