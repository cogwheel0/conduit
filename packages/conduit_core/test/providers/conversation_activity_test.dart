import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/chat_database_repository.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/chat_blob_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/sync/sync_engine.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

final class _ActiveConversation extends ActiveConversationNotifier {
  @override
  Conversation? build() => null;
}

final class _QuietSyncEngine extends SyncEngine {
  @override
  Future<PullResult?> requestPull({required String reason}) =>
      Future<PullResult?>.value(null);
}

final _activityAt = DateTime.utc(2026, 4, 9, 8);

Conversation _active(String id) => withChatStorageProvenance(
  Conversation(
    id: id,
    title: 'Tide tables',
    createdAt: DateTime.utc(2026, 4, 1),
    updatedAt: _activityAt,
  ),
  ChatStorageKind.openWebUi,
);

void main() {
  late AppDatabase db;
  late AppDatabase directDb;
  late bool previousWarning;

  setUpAll(() {
    previousWarning = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  });
  tearDownAll(() {
    driftRuntimeOptions.dontWarnAboutMultipleDatabases = previousWarning;
  });

  setUp(() {
    db = AppDatabase(NativeDatabase.memory());
    directDb = AppDatabase(NativeDatabase.memory());
  });
  tearDown(() async {
    await db.close();
    await directDb.close();
  });

  ProviderContainer open() {
    final container = ProviderContainer(
      overrides: [
        ...openWebUiStorageOpenOverrides(database: db),
        directLocalDatabaseProvider.overrideWithValue(directDb),
        activeConversationProvider.overrideWith(_ActiveConversation.new),
        isAuthenticatedProvider2.overrideWithValue(true),
        reviewerModeProvider.overrideWithValue(false),
        apiServiceProvider.overrideWithValue(null),
        socketServiceProvider.overrideWithValue(null),
        syncEngineProvider.overrideWith(_QuietSyncEngine.new),
        legacyConversationCachePurgerProvider.overrideWith(
          (ref) => () async {},
        ),
      ],
    );
    addTearDown(container.dispose);
    return container;
  }

  test('activity for a stored chat outside the loaded list dates its row, '
      'and never adds a missing one', () async {
    final container = open();
    await container.read(conversationsProvider.future);
    await db.chatsDao.upsertServerChat(
      rows: ChatBlobMapper.blobToRows(
        chatId: 'harbour',
        title: 'Tide tables',
        createdAt: 1,
        updatedAt: 2,
        blob: <String, dynamic>{
          'title': 'Tide tables',
          'history': {'messages': {}},
        },
      ),
    );
    final loaded = container.read(conversationsProvider).requireValue;
    check(loaded.where((c) => c.id == 'harbour')).isEmpty();

    final notifier = container.read(conversationsProvider.notifier);
    notifier.recordActivity(_active('harbour'));
    notifier.recordActivity(_active('lighthouse'));
    final locks = container.read(chatLocksProvider);
    await locks.runExclusive('harbour', () async {});
    await locks.runExclusive('lighthouse', () async {});

    final row = (await db.chatsDao.getChat('harbour'))!;
    check(row.updatedAt).equals(_activityAt.millisecondsSinceEpoch ~/ 1000);
    check(row.title).equals('Tide tables');
    check(await db.chatsDao.getChat('lighthouse')).isNull();
  });
}
