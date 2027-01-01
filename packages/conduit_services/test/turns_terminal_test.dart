@TestOn('vm')
library;

import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedTerminalIdProvider;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        Folders,
        apiServiceProvider,
        foldersProvider,
        loadConversationProvider,
        openWebUiAuthSessionEpochProvider,
        pendingFolderIdProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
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

/// One terminal, in a list that is read once [listed] completes.
class _Boxes extends TerminalService {
  _Boxes()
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

  final listed = Completer<void>();

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async {
    await listed.future;
    return [
      TerminalServerInfo(
        kind: TerminalServerKind.system,
        selectionId: 'box',
        systemServerId: 'box',
        baseUrl: Uri.parse('https://terminals.example.test'),
        name: 'Box',
      ),
    ];
  }

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async => {};
}
