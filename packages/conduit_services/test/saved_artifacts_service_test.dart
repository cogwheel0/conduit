import 'package:checks/checks.dart';
import 'package:conduit_core/features/artifacts/made_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifact.dart';
import 'package:conduit_core/features/artifacts/saved_artifacts.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/src/saved_artifacts_service.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _mine = '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f10';
const _shared = '7d0c6c1a-20f4-4d0b-9a52-0c1b7f0f6a11';

typedef _Who = ({User? user, bool allowed});

final _who = NotifierProvider<_WhoNow, _Who>(_WhoNow.new);

final class _WhoNow extends Notifier<_Who> {
  @override
  _Who build() => (user: _user('wren'), allowed: true);

  set now(_Who who) => state = who;
}

User _user(String name) => User(
  id: 'user-$name',
  username: name,
  email: '$name@example.test',
  role: 'user',
);

/// `artifacts.*`, over the core's list.
void main() {
  late _Api api;
  late ProviderContainer container;
  late SavedArtifactsService service;

  setUp(() {
    api = _Api();
    container = ProviderContainer(
      overrides: [
        apiServiceProvider.overrideWithValue(api),
        artifactsAccessProvider.overrideWith((ref) => ref.watch(_who).allowed),
        authTokenProvider3.overrideWithValue('session'),
        currentUserProvider2.overrideWith((ref) => ref.watch(_who).user),
      ],
    );
    addTearDown(container.dispose);
    service = SavedArtifactsService(container);
  });

  test('the list says whose each is, and what was asked for stands until '
      'something else is', () async {
    final list = await service.list(const ArtifactListQuery());
    check(list).equals(
      const ArtifactList(
        items: [
          SavedArtifactDto(
            id: _mine,
            title: 'Tide table',
            updatedAtMs: 1798507867203,
            mine: true,
          ),
          SavedArtifactDto(id: _shared, title: 'Boat log', ownerName: 'Robin'),
        ],
        total: 3,
        hasMore: true,
      ),
    );
    await service.list(const ArtifactListQuery());
    check(api.asked).deepEquals([('', SavedArtifactsShown.all, 1)]);

    final found = await service.list(
      const ArtifactListQuery(query: 'tide', shown: 'mine'),
    );
    check((found.query, found.shown)).equals(('tide', 'mine'));
    await service.list(const ArtifactListQuery(more: true));
    await service.list(const ArtifactListQuery(refresh: true));
    check(api.asked.skip(1)).deepEquals([
      ('tide', SavedArtifactsShown.mine, 1),
      ('tide', SavedArtifactsShown.mine, 2),
      ('tide', SavedArtifactsShown.mine, 1),
      ('tide', SavedArtifactsShown.mine, 2),
    ]);
    await check(
      service.list(const ArtifactListQuery(shown: 'everyone')),
    ).throws<RpcError>(
      (it) =>
          it.has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams),
    );
  });

  test('a list that could not be read says why, and is read again when '
      'asked', () async {
    api.refusal = ArtifactRefusal.offline;
    check(await service.list(const ArtifactListQuery()))
        .equals(const ArtifactList(failure: 'offline'));
    api.refusal = null;
    check((await service.list(const ArtifactListQuery(refresh: true))))
      ..has((it) => it.failure, 'failure').isNull()
      ..has((it) => it.items.length, 'items').equals(2);
  });

  test('the next account gets nothing of the last one\'s: offline, signed out '
      'or not allowed, it is only told why', () async {
    await service.list(const ArtifactListQuery());
    final who = container.read(_who.notifier);
    final robin = _user('robin');
    for (final (now, refusal, why) in [
      ((user: robin, allowed: true), ArtifactRefusal.offline, 'offline'),
      ((user: null, allowed: true), null, 'signedOut'),
      ((user: robin, allowed: false), null, 'notAllowed'),
    ]) {
      who.now = (user: _user('wren'), allowed: true);
      api.refusal = null;
      final before = await service.list(const ArtifactListQuery());
      check(because: why, before.items).length.equals(2);
      api.refusal = refusal;
      who.now = now;
      for (final query in const [
        ArtifactListQuery(),
        ArtifactListQuery(refresh: true),
        ArtifactListQuery(more: true),
      ]) {
        check(
          because: why,
          await service.list(query),
        ).equals(ArtifactList(failure: why));
      }
    }
    api.refusal = null;
    who.now = (user: robin, allowed: true);
    final own = await service.list(const ArtifactListQuery(refresh: true));
    check(own.failure).isNull();
    check([for (final item in own.items) item.mine]).deepEquals([false, true]);
  });

  test("deleting answers with the list after it; somebody else's and one the "
      'server refuses say why', () async {
    await service.list(const ArtifactListQuery());
    check((await service.delete(const ArtifactRef(id: _mine))).items).length
        .equals(1);
    Future<void> refused(String id, String code, String reason) =>
        check(service.delete(ArtifactRef(id: id))).throws<RpcError>(
          (it) => it
            ..has((e) => e.code, 'code').equals(code)
            ..has((e) => e.args, 'args').deepEquals({'reason': reason}),
        );
    await refused(_shared, ConduitErrorCodes.unauthorized, 'notOwner');
    check(api.deleted).deepEquals([_mine]);
    api.refusal = ArtifactRefusal.offline;
    await refused(
      '0b6f2c1e-6a53-4f0e-8f55-3c1f6f1f7f11',
      ConduitErrorCodes.offline,
      'offline',
    );
  });
}

final class _Api extends ApiService {
  _Api()
    : super(
        serverConfig: const ServerConfig(
          id: 'harbour',
          name: 'Harbour',
          url: 'https://harbour.example',
        ),
        workerManager: WorkerManager(),
      );

  final asked = <(String, SavedArtifactsShown, int)>[];
  final deleted = <String>[];
  ArtifactRefusal? refusal;

  void _refuse() {
    if (refusal case final reason?) throw ArtifactRefusedException(reason);
  }

  @override
  Future<({List<SavedArtifact> items, int total})> searchArtifacts({
    required String query,
    required SavedArtifactsShown shown,
    required int page,
  }) async {
    asked.add((query, shown, page));
    _refuse();
    return (
      items: page > 1
          ? const <SavedArtifact>[]
          : [
              SavedArtifact(
                id: _mine,
                title: 'Tide table',
                ownerId: 'user-wren',
                ownerName: 'Wren',
                updatedAt: DateTime.fromMillisecondsSinceEpoch(
                  1798507867203,
                  isUtc: true,
                ),
              ),
              const SavedArtifact(
                id: _shared,
                title: 'Boat log',
                ownerId: 'user-robin',
                ownerName: 'Robin',
              ),
            ],
      total: 3,
    );
  }

  @override
  Future<String> getArtifactOwner(String id) async {
    _refuse();
    return 'user-wren';
  }

  @override
  Future<void> deleteArtifact(String id) async {
    _refuse();
    deleted.add(id);
  }
}
