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

  /// Why it does not say what it has.
  ArtifactRefusal? hides;

  /// It says so only once this completes.
  Completer<void>? reads;
  Completer<void>? holds;
  final saved = <(String, Object?)>[];
  final clients = <String>{};

  @override
  Future<({String title, bool mayWrite})> getArtifactAccess(String id) async =>
      unreachable
      ? throw const ArtifactRefusedException(ArtifactRefusal.offline)
      : (title: 'Packing', mayWrite: mayWrite);

  @override
  Future<Map<String, dynamic>> getArtifactState(String id) async {
    await reads?.future;
    if (hides case final reason?) throw ArtifactRefusedException(reason);
    if (unreachable) {
      throw const ArtifactRefusedException(ArtifactRefusal.offline);
    }
    return state;
  }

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
    {'type': 'state', 'without': id, 'state': state},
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

  test('a refused save is not tried again, and one that was waiting '
      'still goes', () async {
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
    server.refuses = null;
    check(await waiting).deepEquals(kept(3));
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
    check(await waiting).deepEquals(kept(6));
  });

  test('what is too much is kept nowhere, and said once', () async {
    final said = [
      {'type': 'saving', 'note': strings.artifactSaveFailed},
    ];
    server.holds = Completer();
    final taken = [
      for (var n = 1; n <= kArtifactSavesWaiting; n++) set('items', n),
    ];
    // Answered while the first is still on its way.
    check(await set('items', 'late')).deepEquals(said);
    for (var n = 0; n < 1000; n++) {
      check(await set('items', 'late')).isEmpty();
    }
    server.holds!.complete();
    for (final (n, save) in taken.indexed) {
      check(await save).deepEquals(kept(n + 1));
    }
    check(server.saved)
        .deepEquals([for (var n = 1; n <= taken.length; n++) ('items', n)]);

    check(await set('items', 0)).deepEquals(kept(sequence));
    check(await set('items', 'a' * kArtifactSaveMaxLength)).deepEquals(said);
    check(server.saved.last).equals(('items', 0));
  });

  Future<List<Object?>> ended() async => [
    for (final message in await saving.receive('{"type":"ended"}'))
      jsonDecode(message),
  ];

  test('a page gone before anything was sent says that nothing was', () async {
    answer = () => Completer<bool>().future;
    final asking = set('items', 3);
    final waiting = set('items', 4);
    await pumpEventQueue();
    check(await ended()).deepEquals([
      {'type': 'saving', 'note': strings.artifactSaveFailed},
    ]);
    check(await asking).isEmpty();
    check(await waiting).isEmpty();
    check(server.saved).isEmpty();
  });

  test('a page gone while the server is asked about earlier changes says that '
      'it is not known', () async {
    await set('items', 3);
    server.losesAnswer = ArtifactRefusal.offline;
    for (var n = 0; n < kArtifactSavesWaiting; n++) {
      final lost = set('$n', n);
      server.unreachable = true;
      check(await lost).deepEquals(unknown(sequence));
      server.unreachable = false;
    }
    server
      ..losesAnswer = null
      ..reads = Completer();
    final waiting = set('more', 1);
    await pumpEventQueue();
    check(await ended()).deepEquals([
      {'type': 'saving', 'note': strings.artifactSaveUnknown},
    ]);
    server.reads!.complete();
    check(await waiting).isEmpty();
  });

  test('once the page is gone from its frame, what was not sent is not, and '
      'the one that was may be saved', () async {
    server.holds = Completer();
    final sent = set('items', 3);
    final waiting = [
      for (var n = 1; n < kArtifactSavesWaiting; n++) set('items', 4),
    ];
    await pumpEventQueue();
    check(await ended()).deepEquals([
      {'type': 'saving', 'note': strings.artifactSaveUnknown},
    ]);
    server.holds!.complete();
    for (final save in [sent, ...waiting]) {
      check(await save).isEmpty();
    }
    check(server.saved).deepEquals([('items', 3)]);
    check(await set('items', 5)).isEmpty();
    check(await ended()).isEmpty();
  });

  test(
    'while too much is not known to be saved, nothing more is sent',
    () async {
      Future<void> lose(String key, Object? value) async {
        server
          ..unreachable = false
          ..losesAnswer = ArtifactRefusal.offline;
        final lost = set(key, value);
        server.unreachable = true;
        check(await lost).deepEquals(unknown(sequence));
        server.losesAnswer = null;
      }

      Map<String, dynamic> shown() => {...server.state};
      await set('items', 3);
      for (var n = 0; n < kArtifactSavesWaiting; n++) {
        await lose('$n', n);
      }
      final sent = server.saved.length;
      check(await set('more', 1))
          .deepEquals(refused(sequence, strings.artifactSaveOffline, shown()));
      for (final (reason, words) in [
        (ArtifactRefusal.notAllowed, strings.artifactSaveNotAllowed),
        (ArtifactRefusal.gone, strings.artifactGone),
        (ArtifactRefusal.failed, strings.artifactSaveFailed),
      ]) {
        server.hides = reason;
        check(await set('more', 1)).deepEquals(refused(sequence, words, shown()));
      }
      server.hides = null;
      check(server.saved).length.equals(sent);
      // The server says what it has: the page hears it, and goes on.
      server
        ..unreachable = false
        ..state = {'items': 3, '0': 'x'};
      check(await set('more', 1)).deepEquals([
        change({
          for (var n = 0; n < kArtifactSavesWaiting; n++)
            '$n': n == 0 ? 'x' : null,
        }),
        ...kept(sequence),
      ]);

      // Few, but long.
      final long = 'a' * (kArtifactSaveMaxLength ~/ 2);
      for (final key in ['a', 'b']) {
        await lose(key, long);
      }
      check(await set('more', 2))
          .deepEquals(refused(sequence, strings.artifactSaveOffline, shown()));

      // Closed while a save is on its way: nothing is told, what the server
      // said before it neither.
      server
        ..unreachable = false
        ..holds = Completer();
      final onItsWay = set('more', 2);
      await pumpEventQueue();
      saving.close();
      server.holds!.complete();
      check(await onItsWay).isEmpty();
    },
  );

  test('what is no save reaches no server', () async {
    for (final payload in [
      'x',
      '[]',
      '{"type":"call","id":1}',
      '{"type":"set","id":1,"key":2}',
    ]) {
      check(await saving.receive(payload)).isEmpty();
    }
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
