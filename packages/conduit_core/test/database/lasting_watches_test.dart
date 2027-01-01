import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final _signedIn = NotifierProvider<_SignedIn, User>(_SignedIn.new);

final class _SignedIn extends Notifier<User> {
  @override
  User build() => const User(
    id: 'ada',
    username: 'ada',
    email: 'ada@example.test',
    role: 'user',
  );

  void rename(String name) => state = state.copyWith(name: name);
}

void main() {
  late AppDatabase db;

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
  });

  Future<void> store(String id) => db.notesDao.mergeServerNote(
    serverRaw: {
      'id': id,
      'user_id': 'ada',
      'title': id,
      'data': {
        'content': {'md': 'High at six'},
      },
      'write_access': true,
      'created_at': 1718000000000000000,
      'updated_at': 1718000000000000000,
    },
    readerId: 'ada',
  );

  final watches = <String, Stream<Object?> Function()>{
    'a list': () => db.notesDao
        .watchNotes(userId: 'ada')
        .map((notes) => [for (final note in notes) note.id].join(' ')),
    'a table': () => db
        .select(db.notes)
        .watch()
        .map((notes) => [for (final note in notes) note.id].join(' ')),
    'one row': () => db.notesDao.watchNote('tides').map((note) => note?.id),
  };
  for (final MapEntry(key: what, value: watch) in watches.entries) {
    test('a watch of $what begun in a transaction goes on after it', () async {
      final seen = <Object?>[];
      Object? ended;
      late StreamSubscription<Object?> watching;
      await db.transaction(() async {
        watching = watch().listen(
          seen.add,
          onError: (Object error) => ended = error,
          onDone: () => ended = 'done',
        );
        await db.notesDao.getNote('tides');
      });
      await pumpEventQueue();
      await store('tides');
      await pumpEventQueue();
      check(ended).isNull();
      check(seen.last).equals('tides');

      await watching.cancel();
      final before = seen.length;
      await store('wind');
      await pumpEventQueue();
      check(seen).length.equals(before);
    });
  }

  test('the list of notes goes on where the account is looked at in the middle '
      'of a write, as its details change', () async {
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith((ref) => db),
        isAuthenticatedProvider2.overrideWithValue(true),
        currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
      ],
    );
    addTearDown(container.dispose);
    var ids = '';
    container.listen(notesListProvider, (_, next) {
      ids = [for (final note in next.value ?? const []) note.id].join(' ');
    });
    await container.read(notesListProvider.future);
    await pumpEventQueue();
    await db.transaction(() async {
      container.read(_signedIn.notifier).rename('Ada');
      container.read(currentUserProvider2);
      for (var i = 0; i < 5; i++) {
        await db.notesDao.getNote('tides');
        await pumpEventQueue(times: 2);
      }
    });
    await pumpEventQueue();
    await store('tides');
    await pumpEventQueue();
    check(ids).equals('tides');
  });
}
