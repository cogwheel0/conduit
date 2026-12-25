import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:drift/native.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  test(
    'a v16 store keeps its notes, and names no conflict copy of before',
    () async {
      final directory = Directory.systemTemp.createTempSync(
        'conduit_conflict_fill_migration',
      );
      final file = File(p.join(directory.path, 'migration.sqlite'));
      AppDatabase? database;
      try {
        database = AppDatabase(NativeDatabase(file));
        for (final (id, of) in [('n1', null), ('c1', 'n1')]) {
          await database.customStatement(
            'INSERT INTO notes (id, title, created_at, updated_at, '
            'is_conflict_copy, conflict_of) VALUES (?, ?, 1, 2, ?, ?)',
            [id, 'Tides', of == null ? 0 : 1, of],
          );
        }
        await database.customStatement(
          'ALTER TABLE notes DROP COLUMN conflict_fill',
        );
        await database.customStatement('PRAGMA user_version = 16');
        await database.close();

        database = AppDatabase(NativeDatabase(file));
        final copy = (await database.notesDao.getNote('c1'))!;
        check(copy.conflictOf).equals('n1');
        check(copy.conflictFill).isNull();
        check((await database.notesDao.conflictCopyOf('n1')).id).isNull();
        final note = (await database.notesDao.getNote('n1'))!;
        await database.notesDao.spawnConflictCopy(note);
        check((await database.notesDao.conflictCopyOf('n1')).id)
            .isNotNull()
            .not((it) => it.equals('c1'));
      } finally {
        await database?.close();
        directory.deleteSync(recursive: true);
      }
    },
  );
}
