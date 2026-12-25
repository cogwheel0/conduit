import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_core/sync/pull_sync.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:path/path.dart' as p;

/// Minimal schema-version-6 fixture containing the two tables touched by the
/// production v6 -> current migration. The attachment table deliberately has
/// its pre-v8 shape so the later receipt-column migration is real as well.
final class _V6MigrationFixture extends GeneratedDatabase {
  _V6MigrationFixture(super.e);

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 6;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (_) async {
      await customStatement('''
CREATE TABLE chats (
  id TEXT NOT NULL PRIMARY KEY,
  deleted INTEGER NOT NULL DEFAULT 0,
  pinned INTEGER NOT NULL DEFAULT 0,
  archived INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  server_updated_at INTEGER
)
''');
      await customStatement('''
CREATE TABLE messages (
  id TEXT NOT NULL,
  chat_id TEXT NOT NULL,
  parent_id TEXT,
  role TEXT NOT NULL,
  content TEXT NOT NULL,
  model TEXT,
  created_at INTEGER NOT NULL,
  order_index INTEGER NOT NULL,
  payload TEXT NOT NULL,
  dirty INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (chat_id, id)
)
''');
      await customStatement('''
CREATE TABLE attachment_queue (
  id TEXT NOT NULL PRIMARY KEY,
  file_path TEXT NOT NULL,
  file_name TEXT NOT NULL,
  file_size INTEGER NOT NULL,
  mime_type TEXT,
  checksum TEXT,
  status TEXT NOT NULL,
  retry_count INTEGER NOT NULL DEFAULT 0,
  next_retry_at INTEGER,
  last_error TEXT,
  file_id TEXT,
  enqueued_at INTEGER NOT NULL
)
''');
    },
  );
}

/// A pre-attachment-queue fixture proves the v6 table creation and v8 column
/// addition do not both attempt to create the same receipt columns.
final class _V5MigrationFixture extends GeneratedDatabase {
  _V5MigrationFixture(super.e);

  @override
  Iterable<TableInfo<Table, Object?>> get allTables => const [];

  @override
  int get schemaVersion => 5;

  @override
  MigrationStrategy get migration => MigrationStrategy(
    onCreate: (_) async {
      await customStatement('''
CREATE TABLE chats (
  id TEXT NOT NULL PRIMARY KEY,
  deleted INTEGER NOT NULL DEFAULT 0,
  pinned INTEGER NOT NULL DEFAULT 0,
  archived INTEGER NOT NULL DEFAULT 0,
  updated_at INTEGER NOT NULL,
  server_updated_at INTEGER
)
''');
      await customStatement('''
CREATE TABLE messages (
  id TEXT NOT NULL,
  chat_id TEXT NOT NULL,
  parent_id TEXT,
  role TEXT NOT NULL,
  content TEXT NOT NULL,
  model TEXT,
  created_at INTEGER NOT NULL,
  order_index INTEGER NOT NULL,
  payload TEXT NOT NULL,
  dirty INTEGER NOT NULL DEFAULT 0,
  PRIMARY KEY (chat_id, id)
)
''');
    },
  );
}

void main() {
  test(
    'v5 upgrade creates the current attachment receipt shape once',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'conduit_attachment_receipt_migration',
      );
      final databaseFile = File(p.join(directory.path, 'migration.sqlite'));
      AppDatabase? database;
      try {
        final v5 = _V5MigrationFixture(NativeDatabase(databaseFile));
        await v5.customSelect('SELECT 1').get();
        await v5.close();

        database = AppDatabase(NativeDatabase(databaseFile));
        await _expectChatListIndex(database);
      } finally {
        await database?.close();
        if (directory.existsSync()) directory.deleteSync(recursive: true);
      }
    },
  );

  for (final present in ['durable_key', 'receipt_held', 'both']) {
    test(
      'resumes v6 with $present already added without losing receipts',
      () async {
        final dir = Directory.systemTemp.createTempSync('attachment-upgrade');
        addTearDown(() => dir.delete(recursive: true));
        final file = File(p.join(dir.path, 'migration.sqlite'));
        final v6 = _V6MigrationFixture(NativeDatabase(file));
        await v6.customStatement(
          "INSERT INTO attachment_queue (id,file_path,file_name,file_size,status,enqueued_at) VALUES ('r','file','file',4,'pending',1)",
        );
        if (present != 'receipt_held') {
          await v6.customStatement(
            'ALTER TABLE attachment_queue ADD COLUMN durable_key TEXT',
          );
          await v6.customStatement(
            "UPDATE attachment_queue SET durable_key = 'kept'",
          );
        }
        if (present != 'durable_key') {
          await v6.customStatement(
            'ALTER TABLE attachment_queue ADD COLUMN receipt_held INTEGER NOT NULL DEFAULT 0',
          );
          await v6.customStatement(
            'UPDATE attachment_queue SET receipt_held = 1',
          );
        }
        await v6.close();
        final db = AppDatabase(NativeDatabase(file));
        addTearDown(db.close);
        final receipt = await db
            .customSelect(
              'SELECT durable_key, receipt_held FROM attachment_queue',
            )
            .getSingle();
        expect(receipt.data, {
          'durable_key': present == 'receipt_held' ? null : 'kept',
          'receipt_held': present == 'durable_key' ? 0 : 1,
        });
        await _expectChatListIndex(db);
      },
    );
  }

  test('v6 upgrade creates the bounded chat-list index idempotently', () async {
    final directory = Directory.systemTemp.createTempSync(
      'conduit_chat_list_index_migration',
    );
    final databaseFile = File(p.join(directory.path, 'migration.sqlite'));
    AppDatabase? database;
    try {
      final v6 = _V6MigrationFixture(NativeDatabase(databaseFile));
      await v6.customSelect('SELECT 1').get();
      await v6.close();

      database = AppDatabase(NativeDatabase(databaseFile));
      await _expectChatListIndex(database);

      // Restore the genuine v6 table shape and version while deliberately
      // leaving the chat-list index in place. Reopening AppDatabase now runs
      // the production migration a second time; its IF NOT EXISTS is what is
      // under test, rather than a test-local CREATE INDEX statement.
      await database.customStatement(
        'DROP INDEX IF EXISTS attachment_queue_durable_key_unique',
      );
      await database.customStatement(
        'ALTER TABLE attachment_queue DROP COLUMN durable_key',
      );
      await database.customStatement(
        'ALTER TABLE attachment_queue DROP COLUMN receipt_held',
      );
      await database.customStatement('PRAGMA user_version = 6');
      await database.close();
      database = null;

      database = AppDatabase(NativeDatabase(databaseFile));
      await _expectChatListIndex(database);
    } finally {
      await database?.close();
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    }
  });

  for (final (version, lacks) in [
    (
      8,
      [
        'DROP INDEX IF EXISTS idx_messages_chat_parent_role',
        'ALTER TABLE chats DROP COLUMN held_unread',
        'DROP INDEX IF EXISTS idx_chats_held_text',
        'ALTER TABLE chats DROP COLUMN held_text_at',
      ],
    ),
    (
      14,
      [
        'DROP INDEX IF EXISTS idx_chats_held_text',
        'ALTER TABLE chats DROP COLUMN held_text_at',
      ],
    ),
  ]) {
    test(
      'v$version upgrade adds the branch index and unread hold, idempotently',
      () async {
        final directory = Directory.systemTemp.createTempSync(
          'conduit_message_branch_index_migration',
        );
        final databaseFile = File(p.join(directory.path, 'migration.sqlite'));
        AppDatabase? database;
        try {
          database = AppDatabase(NativeDatabase(databaseFile));
          await database.customSelect('SELECT 1').get();
          for (final statement in lacks) {
            await database.customStatement(statement);
          }
          await database.customStatement('PRAGMA user_version = $version');
          await database.close();
          database = null;

          database = AppDatabase(NativeDatabase(databaseFile));
          await _expectChatListIndex(database);
          await database.close();
          database = null;

          database = AppDatabase(NativeDatabase(databaseFile));
          await _expectChatListIndex(database);
        } finally {
          await database?.close();
          if (directory.existsSync()) directory.deleteSync(recursive: true);
        }
      },
    );
  }

  test('a chat held unread at schema 14 for the server\'s text stays held '
      'through a read until the next cycle stores that text', () async {
    final directory = Directory.systemTemp.createTempSync(
      'conduit_held_text_migration',
    );
    final databaseFile = File(p.join(directory.path, 'migration.sqlite'));
    var now = 7000;
    final server = FakeOpenWebUiServer(nowEpochSeconds: () => now);
    Map<String, dynamic> weatherLog(String answer) => {
      'title': 'Weather log',
      'history': {
        'messages': {
          'q1': {
            'id': 'q1',
            'parentId': null,
            'childrenIds': ['a1'],
            'role': 'user',
            'content': 'Why do gales veer?',
          },
          'a1': {
            'id': 'a1',
            'parentId': 'q1',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': answer,
            'done': true,
          },
        },
        'currentId': 'a1',
      },
    };
    const fuller = 'Gales veer as the warm front passes';
    server.seedChat(
      id: 'srv-gale',
      blob: weatherLog('Gales veer'),
      createdAt: 100,
      updatedAt: 7000,
    );
    final locks = ConversationLocks();
    Future<void> cycle(AppDatabase db) =>
        PullSync(client: FakeSyncApiClient(server), db: db, locks: locks).run();
    Future<ChatRow> chat(AppDatabase db) async =>
        (await db.chatsDao.getChat('srv-gale'))!;
    AppDatabase? database;
    try {
      database = AppDatabase(NativeDatabase(databaseFile));
      await cycle(database);
      // At schema 14, a push of this device's landed at 7300 and left the
      // server's fuller answer unstored here: held unread, with no date.
      now = 7300;
      server.saveFromTask('srv-gale', weatherLog(fuller));
      await database.customStatement(
        'UPDATE chats SET server_updated_at = 7300, held_unread = 1, '
        "last_read_at = 7000 WHERE id = 'srv-gale'",
      );
      // Cycles since moved the watermark past the push.
      await database.syncMetaDao.setPullWatermark(7400);
      await database.customStatement(
        'DROP INDEX IF EXISTS idx_chats_held_text',
      );
      await database.customStatement(
        'ALTER TABLE chats DROP COLUMN held_text_at',
      );
      await database.customStatement('PRAGMA user_version = 14');
      await database.close();
      database = null;

      database = AppDatabase(NativeDatabase(databaseFile));
      await database.chatsDao.setLastReadAt('srv-gale', 7300);
      check((await chat(database)).heldUnread).isTrue();

      await cycle(database);
      check((await database.messagesDao.getMessage('srv-gale', 'a1'))?.content)
          .equals(fuller);
      check((await chat(database)).heldTextAt).isNull();
      await database.chatsDao.setLastReadAt('srv-gale', 7300);
      check((await chat(database)).heldUnread).isFalse();
    } finally {
      await database?.close();
      if (directory.existsSync()) directory.deleteSync(recursive: true);
    }
  });
}

Future<void> _expectChatListIndex(AppDatabase database) async {
  check(database.schemaVersion).equals(16);
  final indexRow = await database
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_chats_list_window'",
      )
      .getSingle();
  final normalizedSql = indexRow
      .read<String>('sql')
      .replaceAll(RegExp(r'\s+'), ' ');
  check(normalizedSql)
      .contains('(deleted, pinned, archived, updated_at DESC, id ASC)');
  final attachmentColumns = await database
      .customSelect('PRAGMA table_info(attachment_queue)')
      .get();
  final columnNames = attachmentColumns
      .map((row) => row.read<String>('name'))
      .toSet();
  check(columnNames).contains('durable_key');
  check(columnNames).contains('receipt_held');
  final chatColumns = await database
      .customSelect('PRAGMA table_info(chats)')
      .get();
  check(chatColumns.map((row) => row.read<String>('name')).toSet())
    ..contains('user_id')
    ..contains('held_unread')
    ..contains('held_text_at');
  final receiptIndex = await database
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'attachment_queue_durable_key_unique'",
      )
      .getSingle();
  check(receiptIndex.read<String>('sql')).contains('durable_key');
  final heldTextIndex = await database
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_chats_held_text'",
      )
      .getSingle();
  check(heldTextIndex.read<String>('sql'))
      .contains('WHERE held_text_at IS NOT NULL');
  final messageIndex = await database
      .customSelect(
        "SELECT sql FROM sqlite_master WHERE type = 'index' "
        "AND name = 'idx_messages_chat_parent_role'",
      )
      .getSingle();
  final normalizedMessageSql = messageIndex
      .read<String>('sql')
      .replaceAll(RegExp(r'\s+'), ' ');
  check(normalizedMessageSql)
      .contains('(chat_id, parent_id, role, created_at, order_index, id)');
}
