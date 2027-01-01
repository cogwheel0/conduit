@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/auth/auth_state_manager.dart' show AuthStatus;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show openWebUiDirectConnectionsMovedToTetherProvider;
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/machine_id.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        Folders,
        activeConversationProvider,
        activeServerProvider,
        apiServiceProvider,
        foldersProvider,
        loadConversationProvider,
        openWebUiAuthSessionEpochProvider,
        pendingFolderIdProvider,
        socketServiceProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/sync/pull_sync.dart' show PullResult;
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart' show openWebUiStorageOpenOverrides;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart' show NativeDatabase;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The terminal a chat's tools run on is the one the account selected
/// (`terminal.select`) when the turn goes out, whichever way it goes out:
/// typed, a queued batch, words in a call. Every send reads it from the
/// chat's scope, so the scope follows the account's selection.
void main() {
  test("a chat's scope takes the terminal the account selects, as it is "
      'selected', () async {
    final epoch = Object();
    final now = DateTime.utc(2026, 11, 2);
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        apiServiceProvider.overrideWith((ref) => null),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour logs',
            createdAt: now,
            updatedAt: now,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final turns = TurnsService(container, EventBus());
    addTearDown(turns.dispose);
    container.read(selectedTerminalIdProvider.notifier).set('box-a');

    // A chat a window holds open: its queue and its calls send from here
    // without a typed send choosing anything first.
    final scope = await turns.holdScope('chat-harbour');
    addTearDown(() => turns.releaseScope('chat-harbour'));
    check(scope.read(selectedTerminalIdProvider)).equals('box-a');

    container.read(selectedTerminalIdProvider.notifier).set('box-b');
    check(
      because: 'a queued or voice turn would still run on the last terminal',
      scope.read(selectedTerminalIdProvider),
    ).equals('box-b');

    container.read(selectedTerminalIdProvider.notifier).clear();
    check(scope.read(selectedTerminalIdProvider)).isNull();
  });

  test('a message sent right after a terminal is picked goes with it, before '
      'the list of them is read', () async {
    final epoch = Object();
    final now = DateTime.utc(2026, 11, 2);
    final boxes = _Boxes();
    addTearDown(boxes.api.dispose);
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        apiServiceProvider.overrideWith((ref) => null),
        terminalServiceProvider.overrideWithValue(boxes),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour logs',
            createdAt: now,
            updatedAt: now,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    final turns = TurnsService(container, EventBus());
    addTearDown(turns.dispose);
    final scope = await turns.holdScope('chat-harbour');
    addTearDown(() => turns.releaseScope('chat-harbour'));
    String? sentWith() => scope.read(selectedTerminalIdProvider);

    final pick = terminals.select('box');
    check(sentWith()).equals('box');
    boxes.listed.complete();
    check((await pick).selectedId).equals('box');

    // One that is not there is let go of again.
    final gone = terminals.select('gone');
    check(sentWith()).equals('gone');
    await check(gone).throws<RpcError>(
      (error) => error
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
        ..has((e) => e.args['selectedId'], 'picked').equals('box'),
    );
    check(sentWith()).equals('box');
  });

  test('a chat that was put on a terminal runs there from its first turn on, and '
      'another picked in it goes with the next message at once', () async {
    final epoch = Object();
    final now = DateTime.utc(2026, 11, 2);
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    final boxes = _Boxes();
    addTearDown(boxes.api.dispose);
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        apiServiceProvider.overrideWithValue(boxes.api),
        isAuthenticatedProvider2.overrideWithValue(true),
        authStatusProvider.overrideWithValue(AuthStatus.authenticated),
        authTokenProvider3.overrideWithValue('token'),
        openWebUiDatabaseAccessProvider.overrideWithBuild(
          (_, _) => OpenWebUiDatabaseAccessPhase.open,
        ),
        appDatabaseProvider.overrideWithValue(store),
        activeServerProvider.overrideWith((ref) async => null),
        openWebUiDirectConnectionsMovedToTetherProvider.overrideWithValue(true),
        terminalServiceProvider.overrideWithValue(boxes),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Harbour logs',
            createdAt: now,
            updatedAt: now,
            metadata: {
              kChatMachineMetadataKey: ?switch (id) {
                'on-box' => 'box',
                'on-none' => '',
                'on-gone' => 'gone',
                _ => null,
              },
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
    final turns = TurnsService(container, EventBus());
    addTearDown(turns.dispose);
    container.read(selectedTerminalIdProvider.notifier).set('elsewhere');
    Future<String? Function()> open(String id) async {
      final scope = await turns.holdScope(id);
      addTearDown(() => turns.releaseScope(id));
      return () => scope.read(selectedTerminalIdProvider);
    }

    var opened = false;
    final opening = open('on-box').whenComplete(() => opened = true);
    await pumpEventQueue();
    check(because: 'the terminals are not read yet', opened).isFalse();
    boxes.listed.complete();
    final box = await opening;
    final none = await open('on-none');
    final gone = await open('on-gone');
    final plain = await open('plain');
    List<String?> all() => [box(), none(), gone(), plain()];
    check(all()).deepEquals(['box', null, null, 'elsewhere']);

    // The one for all changes those alone that say nothing.
    container.read(selectedTerminalIdProvider.notifier).clear();
    check(all()).deepEquals(['box', null, null, null]);

    boxes.listed = Completer();
    final pick = terminals.select('box', scopeId: 'on-none');
    check(all()).deepEquals(['box', 'box', null, null]);
    boxes.listed.complete();
    await pick;
    await terminals.select(null, scopeId: 'on-box');
    check(all()).deepEquals([null, 'box', null, null]);

    // Put on it in the browser while it is open here.
    final shown = (await turns.holdScope(
      'plain',
    )).read(activeConversationProvider.notifier);
    turns.releaseScope('plain');
    shown.set(
      shown.state!.copyWith(metadata: const {kChatMachineMetadataKey: 'box'}),
    );
    await pumpEventQueue();
    check(all()).deepEquals([null, 'box', null, 'box']);
    check(container.read(selectedTerminalIdProvider)).isNull();
  });

  // The daemon's own open copy can be from before, and the chat list may have heard of
  // the change before the copy came: nothing else tells the window then.
  test('a chat put on another terminal in the browser runs there, and its menu '
      'ticks it, once its copy is here, open in the daemon or not', () async {
    for (final held in [true, false]) {
      final store = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(store.close);
      addTearDown(device.close);
      Future<void> stored(int at, String terminal) =>
          store.chatsDao.mergeServerChat(
            server: ChatBlobMapper.blobToRows(
              chatId: 'tides',
              title: 'Tides',
              createdAt: 1,
              updatedAt: at,
              blob: {
                'title': 'Tides',
                'machine_id': terminal,
                'history': {
                  'currentId': 'q',
                  'messages': {
                    'q': {'id': 'q', 'role': 'user', 'content': 'High tide?'},
                  },
                },
              },
            ),
          );
      await stored(10, 'box');
      final boxes = _Boxes(['box', 'shed'])..listed.complete();
      addTearDown(boxes.api.dispose);
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: store),
          directLocalDatabaseProvider.overrideWithValue(device),
          apiServiceProvider.overrideWithValue(boxes.api),
          socketServiceProvider.overrideWithValue(null),
          isAuthenticatedProvider2.overrideWithValue(true),
          openWebUiDirectConnectionsMovedToTetherProvider.overrideWithValue(
            true,
          ),
          terminalServiceProvider.overrideWithValue(boxes),
          syncEngineProvider.overrideWith(_NoPulls.new),
        ],
      );
      addTearDown(container.dispose);
      // As a window asks again: with the word that the chat changed.
      final told = <Future<String?>>[];
      late final Future<String?> Function() ticked;
      final events = EventBus()
        ..tap((event, _, _) {
          if (event == ConduitEvents.chatsChanged) told.add(ticked());
        });
      final turns = TurnsService(container, events);
      addTearDown(turns.dispose);
      final composer = ComposerService(container, readChat: turns.readChat);
      final terminals = TerminalsService(
        container,
        fixedMachineOf: composer.fixedMachineOf,
      );
      addTearDown(terminals.dispose);
      ticked = () async => (await terminals.servers('tides')).selectedId;
      const shown = EventSubscription(scopes: ['tides']);
      events
        ..attach('window', (_) {})
        ..subscribe('window', shown);
      turns.catchUp('window', shown);
      final scope = held ? await turns.holdScope('tides') : null;
      check(because: 'held: $held', await ticked()).equals('box');

      await stored(20, 'shed');
      await pumpEventQueue(times: 100);
      check(because: 'held: $held', await ticked()).equals('shed');
      check(because: 'held: $held', await Future.wait(told))
          .deepEquals(['shed']);
      // A window that went to another chat is told nothing of this one.
      if (!held) {
        const gone = EventSubscription(scopes: ['moss']);
        events.subscribe('window', gone);
        turns.catchUp('window', gone);
        told.clear();
        await stored(30, 'box');
        await pumpEventQueue(times: 100);
        check(told).isEmpty();
      }
      final next = scope ?? await turns.holdScope('tides');
      check(because: 'the next message', next.read(selectedTerminalIdProvider))
          .equals(held ? 'shed' : 'box');
    }
  });

  // Open WebUI 0.13.5 refuses an answer in such a folder asked for on any
  // other machine.
  test('a chat sent in a folder that fixes its machine runs there, whatever '
      'the account selects', () async {
    final epoch = Object();
    final now = DateTime.utc(2026, 12, 5);
    final container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        apiServiceProvider.overrideWith((ref) => null),
        loadConversationProvider.overrideWith(
          (ref, id) async => Conversation(
            id: id,
            title: 'Glaze test',
            createdAt: now,
            updatedAt: now,
          ),
        ),
        foldersProvider.overrideWith(
          () => _Folders(const [
            Folder(
              id: 'kiln',
              name: 'Kiln jobs',
              data: {'machine_id': 'buildbox'},
            ),
            Folder(
              id: 'pots',
              name: 'Pots',
              data: {'machine_id': 'template:wheel'},
            ),
          ]),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(foldersProvider.future);
    final turns = TurnsService(container, EventBus());
    addTearDown(turns.dispose);
    container.read(selectedTerminalIdProvider.notifier).set('sparebox');

    // Given its folder as a send in the folder gives it.
    final scope = await turns.holdScope('chat-glaze');
    addTearDown(() => turns.releaseScope('chat-glaze'));
    check(scope.read(selectedTerminalIdProvider)).equals('sparebox');
    scope.read(pendingFolderIdProvider.notifier).set('kiln');
    await pumpEventQueue();
    check(scope.read(selectedTerminalIdProvider)).equals('buildbox');

    container.read(selectedTerminalIdProvider.notifier).clear();
    check(scope.read(selectedTerminalIdProvider)).equals('buildbox');

    // A machine a folder only suggests is not applied: the account's
    // selection of none stands.
    scope.read(pendingFolderIdProvider.notifier).set('pots');
    await pumpEventQueue();
    check(scope.read(selectedTerminalIdProvider)).isNull();
  });
}

class _Folders extends Folders {
  _Folders(this._folders);

  final List<Folder> _folders;

  @override
  Future<List<Folder>> build() async => _folders;
}

/// Terminals, one by default, in a list that is read once [listed] completes.
class _Boxes extends TerminalService {
  _Boxes([this.ids = const ['box']])
    : super(
        ApiService(
          serverConfig: const ServerConfig(
            id: 'harbour',
            name: 'Harbour',
            url: 'https://chat.example.test',
          ),
          workerManager: WorkerManager(),
        ),
      );

  final List<String> ids;
  var listed = Completer<void>();

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async {
    await listed.future;
    return [
      for (final id in ids)
        TerminalServerInfo(
          kind: TerminalServerKind.system,
          selectionId: id,
          systemServerId: id,
          baseUrl: Uri.parse('https://terminals.example.test'),
          name: id,
        ),
    ];
  }

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async => {};
}

/// Pulls nothing: what comes from the server is put in the store by the test.
final class _NoPulls extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();

  @override
  Future<PullResult?> requestPull({String reason = ''}) async => null;

  @override
  Future<Conversation?> pullChatNow(String id) async => null;
}
