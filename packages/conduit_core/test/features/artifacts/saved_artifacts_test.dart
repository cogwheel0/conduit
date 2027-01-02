import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/artifact_opener.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/backend_config.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/artifacts_server.dart';

typedef _Who = ({String? user, String session, bool admin});

final _who = NotifierProvider<_WhoNow, _Who>(_WhoNow.new);

final class _WhoNow extends Notifier<_Who> {
  @override
  _Who build() => (user: 'user-wren', session: 'session-1', admin: false);

  set now(_Who who) => state = who;
}

final class _Config extends BackendConfigNotifier {
  _Config(this._features);

  final Map<String, Object?> _features;

  @override
  Future<BackendConfig?> build() async =>
      BackendConfig.fromJson({'version': '0.14.3', 'features': _features})
          .copyWith(serverId: 'harbour');
}

final class _Permissions extends AccountPermissions {
  _Permissions(this._permissions);

  final Map<String, dynamic>? _permissions;

  @override
  Map<String, dynamic>? build() => _permissions;

  set now(Map<String, dynamic> permissions) => state = permissions;
}

void main() {
  late ArtifactsServer server;
  late ProviderContainer container;

  Future<void> signIn({
    Map<String, Object?> features = const {'enable_artifacts': true},
    Map<String, dynamic>? permissions = const {
      'features': {'artifacts': true},
    },
  }) async {
    final workers = WorkerManager();
    container = ProviderContainer(
      overrides: [
        workerManagerProvider.overrideWithValue(workers),
        backendConfigProvider.overrideWith(() => _Config(features)),
        accountPermissionsProvider.overrideWith(
          () => _Permissions(permissions),
        ),
        currentUserProvider2.overrideWith((ref) {
          final who = ref.watch(_who);
          final user = who.user;
          return user == null
              ? null
              : User(
                  id: user,
                  username: user,
                  email: '$user@example.test',
                  role: who.admin ? 'admin' : 'user',
                );
        }),
        authTokenProvider3.overrideWith((ref) => ref.watch(_who).session),
        apiServiceProvider.overrideWith((ref) {
          ref.watch(_who.select((who) => who.session));
          return ApiService(
            serverConfig: ServerConfig(
              id: 'harbour',
              name: 'Harbour',
              url: server.origin,
            ),
            workerManager: workers,
            authToken: 'signed-in',
          );
        }),
      ],
    );
    addTearDown(() {
      container.dispose();
      workers.dispose();
    });
    await container.read(backendConfigProvider.future);
  }

  setUp(() async {
    server = await ArtifactsServer.start();
    addTearDown(server.close);
  });

  SavedArtifacts list() => container.read(savedArtifactsProvider.notifier);
  SavedArtifactsData data() =>
      container.read(savedArtifactsProvider).requireValue;
  List<String> titles() => [for (final item in data().items) item.title];
  List<String> ids(Iterable<int> all) => [
    for (final n in all) ArtifactsServer.idOf(n),
  ];
  Future<SavedArtifactsData> first() async {
    await list().settled();
    return switch (container.read(savedArtifactsProvider)) {
      AsyncData(:final value) => value,
      final refused => throw refused.error!,
    };
  }

  Future<void> refused(Future<void> call, ArtifactRefusal reason) => check(call)
      .throws<ArtifactRefusedException>(
        (it) => it.has((e) => e.reason, 'reason').equals(reason),
      );

  test('a row is its title and its owner on one line, as plain text, never '
      'too long; what can\'t be opened is left out', () async {
    server.artifacts.addAll([
      ArtifactsServer.artifact(
        1,
        title: 'Tide table\n <b>for</b> the \u202Eharbour',
        owner: 'user-robin',
        name: 'Robin\n${'n' * 400}',
      ),
      {...ArtifactsServer.artifact(2), 'id': '../../users'},
      {...ArtifactsServer.artifact(3), 'user': null},
    ]);
    await signIn();
    final items = (await first()).items;
    check(items.map((item) => item.title))
        .deepEquals(['Tide table <b>for</b> the _harbour', 'Tide table 3']);
    check(items.first)
      ..has((it) => it.ownerName.length, 'length').equals(201)
      ..has((it) => it.ownerName, 'owner').startsWith('Robin nnn')
      ..has((it) => it.ownedBy('user-wren'), 'mine').isFalse()
      ..has((it) => it.updatedAt, 'updated').equals(
        DateTime.fromMicrosecondsSinceEpoch(1798507866203414, isUtc: true),
      );
    check(items.last.ownerName).isEmpty();
  });

  test('every page is read once, and none after the last', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 130; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    check(data())
      ..has((it) => it.total, 'total').equals(130)
      ..has((it) => it.hasMore, 'more').isTrue();
    await Future.wait([list().loadMore(), list().loadMore()]);
    check(data().items).length.equals(120);
    await list().loadMore();
    check(data().hasMore).isFalse();
    await list().loadMore();
    check([for (final item in data().items) item.id])
        .deepEquals(ids(Iterable.generate(130)));
    check(server.asked).length.equals(3);
  });

  test('an artifact made or deleted elsewhere while one scrolls leaves none '
      'out, and none is there twice', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 130; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    server.artifacts.insert(0, ArtifactsServer.artifact(900));
    await list().loadMore();
    check([for (final item in data().items) item.id])
        .deepEquals(ids([900, for (var n = 0; n < 119; n++) n]));
    server.artifacts.removeRange(0, 3);
    await list().loadMore();
    check([for (final item in data().items) item.id])
        .deepEquals(ids([for (var n = 2; n < 130; n++) n]));
    // Changed, the last one comes to the front: the total stays.
    await list().show(query: 'tide');
    server.artifacts.insert(0, server.artifacts.removeLast());
    await list().loadMore();
    check([for (final item in data().items) item.id])
        .deepEquals(ids([129, for (var n = 2; n < 121; n++) n]));
  });

  test('the next page asked for while the list is read waits for that read, '
      'and is read once', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 130; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    final opening = first();
    await Future.wait([list().loadMore(), list().loadMore()]);
    await opening;
    await list().settled();
    check([for (final item in data().items) item.id])
        .deepEquals(ids(Iterable.generate(120)));
    check(server.asked).length.equals(2);

    await list().show(query: 'table');
    server.artifacts.first['title'] = 'Tide table, new';
    server.asked.clear();
    final gate = server.gate = Completer<void>();
    final arrived = server.nextSearch();
    final reading = list().refresh();
    final more = [list().loadMore(), list().loadMore()];
    await arrived;
    await pumpEventQueue();
    check(server.asked).length.equals(1);
    server.gate = null;
    gate.complete();
    await reading;
    await Future.wait(more);
    check(titles().first).equals('Tide table, new');
    check([for (final item in data().items) item.id])
        .deepEquals(ids(Iterable.generate(120)));
    check(server.asked).length.equals(2);
  });

  test('the next page waiting for a read ends quietly with the list', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 70; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    final gate = server.gate = Completer<void>();
    final arrived = server.nextSearch();
    unawaited(list().refresh());
    final more = list().loadMore();
    await arrived;
    container.dispose();
    gate.complete();
    await more;
    check(server.asked).length.equals(2);
  });

  test('a search and whose they are go to the server, and only the answer '
      'to the last counts, the very first read\'s too', () async {
    server.artifacts.addAll([
      ArtifactsServer.artifact(1),
      ArtifactsServer.artifact(2, title: 'Boat log'),
      ArtifactsServer.artifact(3, title: 'Boat list', owner: 'user-robin'),
    ]);
    await signIn();
    final gate = server.gate = Completer<void>();
    server.holds = (search) => search.queryParameters['query'] != 'boat';
    final opening = first();
    final typing = list().show(query: 'b');
    await list().show(query: ' boat ');
    check(titles()).deepEquals(['Boat log', 'Boat list']);
    gate.complete();
    await typing;
    check((await opening).query).equals('boat');
    check(titles()).deepEquals(['Boat log', 'Boat list']);

    await list().show(shown: SavedArtifactsShown.shared);
    check(titles()).deepEquals(['Boat list']);
    await list().show(query: '', shown: SavedArtifactsShown.mine);
    check(titles()).deepEquals(['Tide table 1', 'Boat log']);
  });

  test('a deleted one leaves the list, no late answer brings it back, and '
      'the next page leaves none out', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 70; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    final gate = server.gate = Completer<void>();
    final reading = list().refresh();
    while (server.asked.length < 2) {
      await pumpEventQueue();
    }
    await list().delete(ArtifactsServer.idOf(5));
    gate.complete();
    await reading;
    server.gate = null;
    check([for (final item in data().items) item.id])
        .not((it) => it.contains(ArtifactsServer.idOf(5)));
    await list().loadMore();
    check([for (final item in data().items) item.id]).deepEquals(
      ids([
        for (var n = 0; n < 70; n++)
          if (n != 5) n,
      ]),
    );
    check(data().total).equals(69);
    // Gone already: as good as deleted.
    server.artifacts.removeAt(0);
    await list().delete(ArtifactsServer.idOf(0));
    check(data().total).equals(68);
  });

  test('one deleted between two pages of a refresh leaves none out, nor does a '
      'second one as they are read again, and each is counted once', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 121; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    await list().loadMore();
    var gate = server.gate = Completer<void>();
    var arrived = server.nextSearch();
    final reading = list().refresh();
    // The first page is on its way with it; the second is read without.
    for (final goes in [5, null, 7]) {
      await arrived;
      if (goes != null) await list().delete(ArtifactsServer.idOf(goes));
      final held = gate;
      gate = server.gate = Completer<void>();
      arrived = server.nextSearch();
      held.complete();
    }
    server.gate = null;
    gate.complete();
    await reading;
    check(data())
      ..has((it) => it.total, 'total').equals(119)
      ..has((it) => it.hasMore, 'more').isFalse();
    check([for (final item in data().items) item.id]).deepEquals(
      ids([
        for (var n = 0; n < 121; n++)
          if (n != 5 && n != 7) n,
      ]),
    );
  });

  test("somebody else's is not deleted, an admin's right to it or not: the "
      'server is not asked to', () async {
    server
      ..admin = true
      ..artifacts.addAll([
        ArtifactsServer.artifact(1, owner: 'user-robin'),
        ArtifactsServer.artifact(2, title: 'Boat', owner: 'user-robin'),
      ]);
    await signIn();
    container.read(_who.notifier).now = (
      user: 'user-wren',
      session: 'session-1',
      admin: true,
    );
    await list().show(query: 'boat');
    // In the list, and not in it.
    for (final n in [2, 1]) {
      await check(list().delete(ArtifactsServer.idOf(n)))
          .throws<ArtifactNotOwnedException>();
    }
    check(server.asked.where((asked) => asked.startsWith('DELETE'))).isEmpty();
    check(data().items).length.equals(1);
  });

  test('one that is gone when it is opened leaves the list', () async {
    server.artifacts.addAll([
      ArtifactsServer.artifact(1),
      ArtifactsServer.artifact(2),
    ]);
    await signIn();
    await first();
    server.artifacts.removeAt(0);
    await refused(
      container.read(openArtifactProvider)(
        MadeArtifact(id: ArtifactsServer.idOf(1), title: ''),
        dark: false,
        language: 'en',
      ),
      ArtifactRefusal.gone,
    );
    check(titles()).deepEquals(['Tide table 2']);
  });

  test('nothing is kept for the next account, nor for the same one signed in '
      'anew, and no late answer reaches them', () async {
    server.artifacts.addAll([
      for (var n = 0; n < 70; n++) ArtifactsServer.artifact(n),
    ]);
    await signIn();
    await first();
    await list().show(query: 'tide');
    final gate = server.gate = Completer<void>();
    final more = list().loadMore();
    while (server.asked.length < 3) {
      await pumpEventQueue();
    }
    server
      ..gate = null
      ..user = 'user-robin'
      ..artifacts.clear();
    container.read(_who.notifier).now = (
      user: 'user-robin',
      session: 'session-2',
      admin: false,
    );
    check((await first()).items).isEmpty();
    gate.complete();
    await more;
    check(data())
      ..has((it) => it.items, 'items').isEmpty()
      ..has((it) => it.query, 'query').equals('');
  });

  for (final (what, reason) in [
    ('is offline', ArtifactRefusal.offline),
    ('is not signed in', ArtifactRefusal.signedOut),
    ('is not allowed any', ArtifactRefusal.notAllowed),
  ]) {
    test('the next account $what: it gets no row of the last one\'s, not '
        'while its own are read, nor when it asks again', () async {
      server.artifacts.addAll([
        for (var n = 0; n < 70; n++) ArtifactsServer.artifact(n),
      ]);
      await signIn();
      await first();
      final permissions =
          container.read(accountPermissionsProvider.notifier) as _Permissions;
      final told = <AsyncValue<SavedArtifactsData>>[];

      server
        ..user = 'user-robin'
        ..offline = reason == ArtifactRefusal.offline
        ..artifacts.clear()
        ..artifacts.add(
          ArtifactsServer.artifact(200, title: 'Boat', owner: 'user-robin'),
        );
      container.read(_who.notifier).now = (
        user: reason == ArtifactRefusal.signedOut ? null : 'user-robin',
        session: 'session-2',
        admin: false,
      );
      if (reason == ArtifactRefusal.notAllowed) permissions.now = _denied;
      container.listen(
        savedArtifactsProvider,
        (_, now) => told.add(now),
        fireImmediately: true,
      );
      await refused(first(), reason);
      await list().refresh();
      await refused(first(), reason);
      await list().loadMore();
      check(told).isNotEmpty();
      check(told.where((state) => state.hasValue)).isEmpty();

      server.offline = false;
      permissions.now = _allowed;
      container.read(_who.notifier).now = (
        user: 'user-robin',
        session: 'session-2',
        admin: false,
      );
      await list().refresh();
      check(titles()).deepEquals(['Boat']);
      check({
        for (final state in told)
          for (final item in state.value?.items ?? const <SavedArtifact>[])
            item.title,
      }).deepEquals({'Boat'});
    });
  }

  group('refused', () {
    setUp(
      () => server.artifacts.addAll([
        for (var n = 0; n < 70; n++) ArtifactsServer.artifact(n),
      ]),
    );

    for (final (what, features, permissions, access) in [
      ('switched off', {'enable_artifacts': false}, _allowed, false),
      ('no right', {'enable_artifacts': true}, _denied, false),
      ('a server before 0.14.1', {'enable_notes': true}, _allowed, false),
      ('a right not known yet', {'enable_artifacts': true}, null, null),
    ]) {
      test(
        '$what: not offered${access == null ? ', and the server says' : ', nor asked for'}',
        () async {
          server.refuses = true;
          await signIn(features: features, permissions: permissions);
          check(container.read(artifactsAccessProvider)).equals(access);
          check(container.read(artifactsAvailableProvider)).isFalse();
          await refused(first(), ArtifactRefusal.notAllowed);
          await refused(
            list().delete(ArtifactsServer.idOf(1)),
            ArtifactRefusal.notAllowed,
          );
          check(server.asked.isEmpty).equals(access != null);
        },
      );
    }

    test(
      'a right taken away empties the list, and one given fills it',
      () async {
        await signIn();
        await first();
        final permissions =
            container.read(accountPermissionsProvider.notifier) as _Permissions;
        permissions.now = _denied;
        await refused(first(), ArtifactRefusal.notAllowed);
        check(server.asked).length.equals(1);
        permissions.now = _allowed;
        check((await first()).items).length.equals(60);
      },
    );

    test('a search refused while the first read is on its way: the list '
        'says why', () async {
      await signIn();
      final gate = server.gate = Completer<void>();
      final opening = first();
      while (server.asked.isEmpty) {
        await pumpEventQueue();
      }
      server.refuses = true;
      await list().show(query: 'boat');
      gate.complete();
      await refused(opening, ArtifactRefusal.notAllowed);
    });

    test('one gone while the next page is read stays gone when that page '
        'does not come', () async {
      await signIn();
      await first();
      server.onSearch = (_) {
        list().gone(ArtifactsServer.idOf(5));
        server.offline = true;
      };
      await list().loadMore();
      check(data())
        ..has((it) => it.items.length, 'items').equals(59)
        ..has((it) => it.total, 'total').equals(69)
        ..has((it) => it.refusal, 'refusal').equals(ArtifactRefusal.offline);
    });

    test('an older server that was not known as one', () async {
      server.older = true;
      await signIn();
      await refused(first(), ArtifactRefusal.failed);
      await refused(
        list().delete(ArtifactsServer.idOf(1)),
        ArtifactRefusal.failed,
      );
    });

    test('taken away, or out of reach, while the list is open: what was read '
        'stays, with why', () async {
      await signIn();
      await first();
      server.refuses = true;
      await list().loadMore();
      check(data())
        ..has((it) => it.items.length, 'items').equals(60)
        ..has((it) => it.hasMore, 'more').isTrue()
        ..has((it) => it.refusal, 'refusal').equals(ArtifactRefusal.notAllowed);
      server.refuses = false;
      await list().loadMore();
      check(data())
        ..has((it) => it.items.length, 'items').equals(70)
        ..has((it) => it.refusal, 'refusal').isNull();
      await server.close();
      await list().refresh();
      check(data())
        ..has((it) => it.items.length, 'items').equals(70)
        ..has((it) => it.refusal, 'refusal').equals(ArtifactRefusal.offline);
      await list().show(query: 'boat');
      check(container.read(savedArtifactsProvider))
          .has((it) => it.error, 'error')
          .isA<ArtifactRefusedException>();
    });
  });
}

const _allowed = {
  'features': {'artifacts': true},
};
const _denied = {
  'features': {'artifacts': false},
};
