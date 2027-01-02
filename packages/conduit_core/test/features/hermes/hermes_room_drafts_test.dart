import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_drafts.dart';
import 'package:conduit_core/features/hermes/providers/hermes_room_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import '../../support/socket_gateway.dart';

void main() {
  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  late AppDatabase database;
  var refuses = false;
  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    refuses = false;
  });

  ProviderContainer run() {
    final app = ProviderContainer(
      overrides: [
        directLocalDatabaseProvider.overrideWithValue(database),
        hermesApiServiceProvider.overrideWithValue(
          socketHermes(
            SocketGateway(
              (method, _) => switch (method) {
                'groups.disband' when refuses => {
                  'error': {'code': 5000, 'message': 'not now'},
                },
                'groups.disband' => <String, Object?>{},
                _ => null,
              },
            ),
          ),
        ),
        hermesDraftOwnerProvider.overrideWithValue('harbour'),
      ],
    );
    addTearDown(app.dispose);
    return app;
  }

  const standup = (owner: 'harbour', roomId: 'standup');

  Future<String> left() async {
    await pumpEventQueue();
    return run().read(hermesRoomDraftsProvider).read(standup);
  }

  test('the words in the box of a room are there in the next run, in that room '
      'of that connection', () async {
    final drafts = run().read(hermesRoomDraftsProvider)
      ..type(standup, 'Half')
      ..type(standup, 'Half a plan');
    check(await left()).equals('Half a plan');
    for (final other in [
      (owner: 'harbour', roomId: 'tides'),
      (owner: 'shore', roomId: 'standup'),
    ]) {
      check(await drafts.read(other)).isEmpty();
    }
    drafts.type(standup, '');
    check(await left()).isEmpty();
  });

  test('they go with the room once it is disbanded', () async {
    final app = run();
    app.listen(hermesRoomProvider('standup'), (_, _) {});
    app.read(hermesRoomDraftsProvider).type(standup, 'Half a plan');
    final room = app.read(hermesRoomProvider('standup').notifier);
    refuses = true;
    await check(room.disband()).throws<Object>();
    check(await left()).equals('Half a plan');
    refuses = false;
    await room.disband();
    check(await left()).isEmpty();
  });

  test('they go with their connection', () async {
    run().read(hermesRoomDraftsProvider).type(standup, 'Half a plan');
    await pumpEventQueue();
    await database.composerDraftsDao.clearHermes((owner) => owner == 'harbour');
    check(await left()).isEmpty();
  });
}
