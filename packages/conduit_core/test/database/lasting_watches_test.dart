import 'dart:async';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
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

final class _IdleSyncEngine extends SyncEngine {
  @override
  SyncStatus build() => const SyncStatus();
}

void main() {
  late AppDatabase db;

  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
  });

  Future<void> storeChat(String id) => db
      .into(db.chats)
      .insertOnConflictUpdate(
        ChatsCompanion.insert(
          id: id,
          title: id,
          createdAt: 1718000000,
          updatedAt: 1718000000,
          bodySynced: const Value(true),
        ),
      );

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
    'the chats': () => db.chatsDao.watchChatList().map(
      (chats) => [for (final chat in chats) chat.id].join(' '),
    ),
    'a page of the chats': () => db.chatsDao
        .watchChatList(regularLimit: 20, archivedLimit: 0)
        .map((chats) => [for (final chat in chats) chat.id].join(' ')),
    'the recordings of a draft': () => db.composerRecordingsDao
        .watch('chat', 'tides')
        .map((recordings) => [for (final one in recordings) one.id].join(' ')),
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
      await storeChat('tides');
      await db.composerRecordingsDao.create(
        id: 'tides',
        scope: 'chat',
        chatId: 'tides',
        createdAt: 1,
      );
      await pumpEventQueue();
      check(ended).isNull();
      check(seen.last).equals('tides');

      await watching.cancel();
      final before = seen.length;
      await store('wind');
      await storeChat('wind');
      await pumpEventQueue();
      check(seen).length.equals(before);
    });
  }

  final lists = {
    'notes': (ProviderContainer container, void Function(String) show) {
      container.listen(
        notesListProvider,
        (_, next) => show([
          for (final note in next.value ?? const []) note.id,
        ].join(' ')),
      );
      return container.read(notesListProvider.future);
    },
    'chats': (ProviderContainer container, void Function(String) show) {
      container.listen(
        conversationsProvider,
        (_, next) => show([
          for (final chat in next.value ?? const []) chat.title,
        ].join(' ')),
      );
      return container.read(conversationsProvider.future);
    },
  };
  for (final MapEntry(key: what, value: list) in lists.entries) {
    test('the list of $what goes on where the account is looked at in the '
        'middle of a write, as its details change', timeout: const Timeout(
          Duration(seconds: 5),
        ), () async {
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(device.close);
      final container = ProviderContainer(
        overrides: [
          ...openWebUiStorageOpenOverrides(database: db),
          directLocalDatabaseProvider.overrideWithValue(device),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWith((ref) => ref.watch(_signedIn)),
          socketServiceProvider.overrideWithValue(null),
          apiServiceProvider.overrideWithValue(null),
          syncEngineProvider.overrideWith(_IdleSyncEngine.new),
          reviewerModeProvider.overrideWithValue(false),
          legacyConversationCachePurgerProvider.overrideWith(
            (ref) => () async {},
          ),
        ],
      );
      addTearDown(container.dispose);
      final followed = Completer<void>();
      await list(container, (ids) {
        if (ids == 'tides' && !followed.isCompleted) followed.complete();
      });
      await pumpEventQueue();
      await db.transaction(() async {
        container.read(_signedIn.notifier).rename('Ada');
        container
          ..read(currentUserProvider2)
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider);
        for (var i = 0; i < 5; i++) {
          await db.notesDao.getNote('tides');
          await pumpEventQueue(times: 2);
        }
      });
      await pumpEventQueue();
      await store('tides');
      await storeChat('tides');
      await followed.future;
    });
  }
}
