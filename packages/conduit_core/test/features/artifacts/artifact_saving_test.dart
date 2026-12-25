import 'dart:async';
import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/artifact_page.dart';
import 'package:conduit_core/features/artifacts/artifact_saving.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/l10n/core_strings.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// An Open WebUI that keeps what one page saved.
final class _Server implements ApiService {
  Map<String, dynamic> state = {'items': 2};
  bool mayWrite = true;
  ArtifactRefusal? refuses;

  /// What it says instead of an answer once it saved.
  ArtifactRefusal? losesAnswer;
  bool unreachable = false;
  Completer<void>? holds;
  final saved = <(String, Object?)>[];
  final clients = <String>{};

  @override
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) async =>
      unreachable
      ? throw const ArtifactRefusedException(ArtifactRefusal.offline)
      : (title: 'Packing', mayWrite: mayWrite);

  @override
  Future<Map<String, dynamic>> getArtifactState(String id) async => unreachable
      ? throw const ArtifactRefusedException(ArtifactRefusal.offline)
      : state;

  @override
  Future<void> saveArtifactState(
    String id,
    String key,
    Object? value, {
    required String client,
  }) async {
    await holds?.future;
    if (refuses case final reason?) throw ArtifactRefusedException(reason);
    saved.add((key, value));
    clients.add(client);
    state = {...state, key: value};
    if (losesAnswer case final reason?) throw ArtifactRefusedException(reason);
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

/// The same server at another address.
final class _Away extends ApiService {
  _Away(WorkerManager workers)
    : super(
        serverConfig: const ServerConfig(
          id: 's1',
          name: 'Shed',
          url: 'https://away.example',
        ),
        workerManager: workers,
      );

  final saved = <Object?>[];

  @override
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) async =>
      (title: 'Packing', mayWrite: true);

  @override
  Future<void> saveArtifactState(
    String id,
    String key,
    Object? value, {
    required String client,
  }) async => saved.add(value);
}

final _inUse = NotifierProvider<_InUse, ApiService?>(_InUse.new);

final class _InUse extends Notifier<ApiService?> {
  @override
  ApiService? build() => null;

  set now(ApiService api) => state = api;
}

void main() {
  final workers = WorkerManager(maxConcurrentTasks: 1);
  tearDownAll(workers.dispose);
  final strings = CoreStrings.of('en');
  late _Server server;
  late List<String> asked;
  late Future<bool> Function() answer;
  late bool current;
  late ArtifactSaving saving;

  setUp(() {
    server = _Server();
    asked = [];
    answer = () async => true;
    current = true;
    saving = ArtifactSaving(
      page: ArtifactPage(
        document: '',
        baseUrl: '',
        hosts: const [],
        loadsOtherSites: false,
        webAddress: Uri(),
        id: 'a1',
        state: server.state,
      ),
      api: () => current ? server : null,
      confirm: (title) {
        asked.add(title);
        return answer();
      },
      strings: () => strings,
    );
  });

  var sequence = 0;
  setUp(() => sequence = 0);

  Future<List<Object?>> set(String key, Object? value) async => [
    for (final message in await saving.receive(
      jsonEncode({'type': 'set', 'id': ++sequence, 'key': key, 'value': value}),
    ))
      jsonDecode(message),
  ];

  List<Object?> kept(int id) => [
    {'type': 'result', 'id': id, 'value': null},
    {'type': 'saving', 'note': ''},
  ];
  List<Object?> refused(int id, String words, Map<String, dynamic> state) => [
    {'type': 'state', 'state': state},
    {'type': 'result', 'id': id, 'error': words},
    {'type': 'saving', 'note': words},
  ];

  test('one yes is good for the page, and its saves go in order', () async {
    final yes = Completer<bool>();
    answer = () => yes.future;
    final first = set('items', 3);
    final second = set('items', 4);
    await pumpEventQueue();
    check(asked).deepEquals(['Packing']);
    check(server.saved).isEmpty();
    yes.complete(true);
    check(await first).deepEquals(kept(1));
    check(await second).deepEquals(kept(2));
    check(await set('note', null)).deepEquals(kept(3));
    check(server.saved)
        .deepEquals([('items', 3), ('items', 4), ('note', null)]);
    check(asked).length.equals(1);
    check(server.clients).length.equals(1);
  });

  test('a no holds too, and the page gets back what is saved', () async {
    answer = () async => false;
    for (final id in [1, 2]) {
      check(await set('items', 9))
          .deepEquals(refused(id, strings.artifactSaveDeclined, {'items': 2}));
    }
    check(asked).length.equals(1);
    check(server.saved).isEmpty();
  });

  test('an account that may not write is not asked', () async {
    server.mayWrite = false;
    check(await set('items', 9))
        .deepEquals(refused(1, strings.artifactSaveNotAllowed, {'items': 2}));
    check(asked).isEmpty();
  });

  Map<String, Object?> change(Map<String, Object?> changes) => {
    'type': 'change',
    'changes': changes,
  };
  List<Object?> unknown(int id) => [
    {
      'type': 'result',
      'id': id,
      'error': strings.artifactSaveUnknown,
      'kept': true,
    },
    {'type': 'saving', 'note': strings.artifactSaveUnknown},
  ];

  test('a refused save is not tried again, and one that was waiting shows '
      'once it is saved', () async {
    await set('items', 3);
    server
      ..refuses = ArtifactRefusal.failed
      ..holds = Completer();
    final lost = set('items', 4);
    final waiting = set('done', true);
    await pumpEventQueue();
    server.holds!.complete();
    check(await lost)
        .deepEquals(refused(2, strings.artifactSaveFailed, {'items': 3}));
    // It was asked before the page was put back.
    server.refuses = null;
    check(await waiting).deepEquals([
      {
        'type': 'change',
        'changes': {'done': true},
      },
      ...kept(3),
    ]);
    check(server.saved).deepEquals([('items', 3), ('done', true)]);
  });

  test(
    'after a refusal of the server the page gets what others saved',
    () async {
      await set('items', 3);
      server
        ..refuses = ArtifactRefusal.notAllowed
        ..state = {'items': 7};
      check(await set('items', 4))
          .deepEquals(refused(2, strings.artifactSaveNotAllowed, {'items': 7}));
    },
  );

  test(
    'nothing is saved for a page that closed, or for the next account',
    () async {
      final yes = Completer<bool>();
      answer = () => yes.future;
      final asking = set('items', 3);
      final waiting = set('items', 4);
      await pumpEventQueue();
      saving.close();
      yes.complete(true);
      check(await asking).isEmpty();
      check(await waiting).isEmpty();
      check(await set('items', 5)).isEmpty();
      check(server.saved).isEmpty();
    },
  );

  test(
    'the account that goes while the question is open saves nothing',
    () async {
      answer = () async {
        current = false;
        return true;
      };
      check(await set('items', 3))
          .deepEquals(refused(1, strings.artifactSaveFailed, {'items': 2}));
      check(server.saved).isEmpty();
    },
  );

  test(
    'a server that is not there before anything is sent refuses it',
    () async {
      server.unreachable = true;
      check(await set('items', 3))
          .deepEquals(refused(1, strings.artifactSaveOffline, {'items': 2}));
      server.unreachable = false;
      check(await set('items', 3)).deepEquals(kept(2));
    },
  );

  test('a save whose answer is lost is saved when the server says so, and '
      'else is not', () async {
    for (final reason in [ArtifactRefusal.offline, ArtifactRefusal.failed]) {
      server.losesAnswer = reason;
      check(await set('items', [3, reason.name])).deepEquals(kept(sequence));
      server
        ..losesAnswer = null
        ..refuses = reason;
      final has = server.state;
      check(await set('items', 9))
          .deepEquals(refused(sequence, strings.artifactSaveFailed, has));
      server.refuses = null;
    }
  });

  test('where the server can not say, the page keeps its value until it '
      'can', () async {
    await set('items', 3);
    server
      ..losesAnswer = ArtifactRefusal.offline
      ..unreachable = true;
    check(await set('items', 4)).deepEquals(unknown(2));
    server.losesAnswer = null;
    // Another is saved, which does not say what became of the first.
    check(await set('note', 'a')).deepEquals([
      {'type': 'result', 'id': 3, 'value': null},
      {'type': 'saving', 'note': strings.artifactSaveUnknown},
    ]);
    server.refuses = ArtifactRefusal.notAllowed;
    check(await set('note', 'b')).deepEquals(
      refused(4, strings.artifactSaveNotAllowed, {'items': 4, 'note': 'a'}),
    );
    // Somebody else saved it since.
    server
      ..refuses = null
      ..unreachable = false
      ..state = {'items': 7, 'note': 'a'}
      ..holds = Completer();
    final settles = set('done', true);
    final waiting = set('items', 8);
    await pumpEventQueue();
    server.holds!.complete();
    check(await settles).deepEquals([
      change({'items': 7}),
      ...kept(5),
    ]);
    check(await waiting).deepEquals([
      change({'items': 8}),
      ...kept(6),
    ]);
  });

  test('a page that was put back shows again what is not known to be '
      'saved', () async {
    server
      ..refuses = ArtifactRefusal.notAllowed
      ..holds = Completer();
    final first = set('items', 3);
    final lost = set('items', 4);
    await pumpEventQueue();
    server.holds!.complete();
    await first;
    server
      ..refuses = ArtifactRefusal.offline
      ..unreachable = true;
    check(await lost).deepEquals([
      change({'items': 4}),
      ...unknown(2),
    ]);
  });

  test('a save that is refused at once is, in its turn', () async {
    server.holds = Completer();
    final first = set('items', 3);
    final long = set('items', 'a' * kArtifactSaveMaxLength);
    final last = set('items', 5);
    await pumpEventQueue();
    server.holds!.complete();
    check(await first).deepEquals(kept(1));
    check(await long)
        .deepEquals(refused(2, strings.artifactSaveFailed, {'items': 3}));
    check(await last).deepEquals([
      change({'items': 5}),
      ...kept(3),
    ]);
  });

  test('what is no save, or is too long, reaches no server', () async {
    for (final payload in [
      'x',
      '[]',
      '{"type":"call","id":1}',
      '{"type":"set","id":1,"key":2}',
    ]) {
      check(await saving.receive(payload)).isEmpty();
    }
    check(await set('items', 'a' * kArtifactSaveMaxLength))
        .deepEquals(refused(1, strings.artifactSaveFailed, {'items': 2}));
    check(asked).isEmpty();
  });

  test('another address of the server is the same account', () async {
    ApiService client(String id, String url) => ApiService(
      serverConfig: ServerConfig(id: id, name: 'Shed', url: url),
      workerManager: workers,
    );
    final home = client('s1', 'http://home.example');
    final away = _Away(workers);
    final container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWith((ref) => ref.watch(_inUse)),
        openWebUiAuthSessionEpochProvider.overrideWithValue(Object()),
      ],
    );
    addTearDown(container.dispose);
    void use(ApiService api) => container.read(_inUse.notifier).now = api;
    use(home);
    saving = container.read(artifactSavingProvider)(
      ArtifactPage(
        document: '',
        baseUrl: '',
        hosts: const [],
        loadsOtherSites: false,
        webAddress: Uri(),
        id: 'a1',
      ),
      (title) => answer(),
    );
    use(away);
    check(await set('items', 3)).deepEquals(kept(1));
    check(away.saved).deepEquals([3]);

    use(client('s2', 'http://home.example'));
    check(await set('items', 4))
        .deepEquals(refused(2, strings.artifactSaveFailed, {'items': 3}));
  });
}
