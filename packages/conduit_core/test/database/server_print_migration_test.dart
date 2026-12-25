import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/server_prints.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test('a v15 store keeps its messages, and knows of no server copy', () async {
    final directory = Directory.systemTemp.createTempSync(
      'conduit_server_print_migration',
    );
    final file = File(p.join(directory.path, 'migration.sqlite'));
    AppDatabase? database;
    try {
      database = AppDatabase(NativeDatabase(file));
      await database.customStatement(
        'INSERT INTO chats (id, title, created_at, updated_at) '
        "VALUES ('srv-kiln', 'Kiln', 100, 200)",
      );
      for (final (index, (id, dirty)) in [('q1', 0), ('a1', 1)].indexed) {
        await database.customStatement(
          'INSERT INTO messages (id, chat_id, role, content, created_at, '
          'order_index, payload, dirty) VALUES (?, ?, ?, ?, ?, ?, ?, ?)',
          [
            id,
            'srv-kiln',
            'user',
            'Cone six',
            100,
            index,
            '{"id":"$id"}',
            dirty,
          ],
        );
      }
      await database.customStatement(
        'ALTER TABLE messages DROP COLUMN server_print',
      );
      await database.customStatement('PRAGMA user_version = 15');
      await database.close();

      database = AppDatabase(NativeDatabase(file));
      final rows = await database.messagesDao.getForChat('srv-kiln');
      check(
        [for (final row in rows) (row.id, row.payload, row.dirty)],
      ).deepEquals([('q1', '{"id":"q1"}', false), ('a1', '{"id":"a1"}', true)]);
      check(rows.every((row) => row.serverPrint == null)).isTrue();
      await database.messagesDao.noteServerCopy('srv-kiln', {'q1': 'print'});
      final after = await database.messagesDao.getForChat('srv-kiln');
      check([for (final row in after) row.serverPrint])
          .deepEquals(['print', null]);
    } finally {
      await database?.close();
      directory.deleteSync(recursive: true);
    }
  });
}
