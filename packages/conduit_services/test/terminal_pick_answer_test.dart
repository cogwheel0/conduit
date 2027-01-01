import 'package:checks/checks.dart';
import 'package:conduit_core/features/terminal/models/terminal_models.dart';
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart';
import 'package:conduit_core/features/terminal/services/terminal_service.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show apiServiceProvider, openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:dio/dio.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// A direct terminal, `pier`, and one of the server's own, `box`.
class _Harbour extends TerminalService {
  _Harbour()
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

  /// What the account's settings name.
  String? marked = 'pier';

  /// Whether the next save is taken; then whether the lists after it can be read.
  var takes = true;
  var reads = true;
  var readsAfter = true;

  /// How many more lists can be read; null for all.
  int? left;

  static Never _away() =>
      throw DioException(requestOptions: RequestOptions(path: '/'));

  @override
  Future<List<TerminalServerInfo>> getAvailableServers() async =>
      reads && (left == null || (left = left! - 1) >= 0)
      ? [
          for (final (id, kind) in [
            ('pier', TerminalServerKind.direct),
            ('box', TerminalServerKind.system),
          ])
            TerminalServerInfo(
              kind: kind,
              selectionId: id,
              systemServerId: id,
              selectedEnabled: marked == id,
              baseUrl: Uri.parse('https://terminals.example.test'),
              name: id,
            ),
        ]
      : _away();

  @override
  Future<Map<String, dynamic>> updateDirectTerminalSelection(
    String? selectedSelectionId,
  ) async {
    reads = readsAfter;
    if (!takes) _away();
    marked = selectedSelectionId;
    return {};
  }
}

void main() {
  late _Harbour harbour;
  late ProviderContainer container;
  late TerminalsService terminals;
  late bool eachItsOwn;

  setUp(() {
    harbour = _Harbour();
    eachItsOwn = false;
    addTearDown(harbour.api.dispose);
    final epoch = Object();
    container = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => epoch),
        apiServiceProvider.overrideWith((ref) => null),
        terminalServiceProvider.overrideWithValue(harbour),
        chatsHaveTheirOwnTerminalProvider.overrideWith((ref) => eachItsOwn),
      ],
    );
    addTearDown(container.dispose);
    terminals = TerminalsService(container);
    addTearDown(terminals.dispose);
  });

  /// What a pick of [id] that fails says is in force; null where it can't say.
  Future<String?> failed(String? id) async {
    try {
      await terminals.select(id);
    } on RpcError catch (error) {
      return error.args['selectedId'];
    }
    throw StateError('taken');
  }

  test('a refused pick says what is in force, by the settings, too', () async {
    check((await terminals.servers('')).selectedId).equals('pier');
    harbour.takes = false;
    check(await failed('box')).equals('pier');
    check(await failed(null)).equals('pier');
    harbour.marked = null;
    check(await failed('box')).equals('');
  });

  test('where the settings cannot be read after it, it says what was taken '
      'here, or nothing', () async {
    harbour
      ..takes = false
      ..readsAfter = false;
    check(await failed('box')).isNull();

    harbour
      ..takes = true
      ..reads = true
      ..readsAfter = true;
    check((await terminals.select(null)).selectedId).isNull();
    harbour
      ..takes = false
      ..readsAfter = false;
    check(await failed('box')).equals('');
  });

  test('a pick that was taken is said, though the list after it cannot be '
      'read', () async {
    harbour.readsAfter = false;
    check(await failed('box')).equals('box');
    harbour.reads = true;
    check(await failed(null)).equals('');
    harbour.reads = true;
    check((await terminals.servers('')).selectedId).isNull();
  });

  test('one in a chat of its own, too, and that chat keeps it', () async {
    eachItsOwn = true;
    for (final (id, said) in [('box', 'box'), (null, '')]) {
      harbour.left = id == null ? 0 : 1;
      await check(terminals.select(id, scopeId: 'chat-harbour')).throws<RpcError>(
        (error) => error.has((e) => e.args['selectedId'], 'picked').equals(said),
      );
      check(container.read(chatTerminalPicksProvider))
          .deepEquals({'chat-harbour': id});
    }
  });

  test('a chat held to a machine has that one, whatever is picked or let go of '
      'for the others', () async {
    final held = TerminalsService(
      container,
      fixedMachineOf: (chatId) async =>
          (
            id: chatId == 'chat-harbour' ? 'box' : null,
            unread: false,
            own: false,
          ),
    );
    addTearDown(held.dispose);
    Future<List<String?>> selected() async => [
      for (final chat in ['chat-harbour', 'chat-ferry', ''])
        (await held.servers(chat)).selectedId,
    ];
    check(await selected()).deepEquals(['box', 'pier', 'pier']);
    final off = held.select(null);
    check(await selected()).deepEquals(['box', null, null]);
    await off;
    await held.select('pier');
    check(await selected()).deepEquals(['box', 'pier', 'pier']);
  });
}
