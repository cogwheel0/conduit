import 'dart:convert';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_timed_deferral.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/key_value_store.dart';
import 'package:conduit_core/testing.dart';
import 'package:drift/drift.dart' show Value, driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:test/test.dart';

import '../support/chat_app.dart';

/// Words written here in a note that was deleted elsewhere, with this device
/// online the whole time.
void main() {
  driftRuntimeOptions.dontWarnAboutMultipleDatabases = true;
  setUp(() => PreferencesStore.debugOverride(InMemoryKeyValueStore()));
  tearDown(PreferencesStore.debugReset);

  for (final sent in [true, false]) {
    test('they are on the server in a copy of the note, '
        '${sent ? 'once their save finds it gone' : 'once a comparison finds '
                  'it gone before their save'}', () async {
      final server = FakeOpenWebUiServer(nowEpochSeconds: () => 7000);
      final db = AppDatabase(NativeDatabase.memory());
      final device = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      addTearDown(device.close);
      final app = ChatApp(db, device, ChatSyncClient(server), online: true);
      addTearDown(app.container.dispose);
      // As a pull brought it, before it was deleted there.
      await db
          .into(db.notes)
          .insert(
            serverToNoteRow({
              'id': 'pier',
              'user_id': FakeOpenWebUiServer.userId,
              'title': 'Pier plan',
              'data': {
                'content': {'json': null, 'html': '', 'md': 'High'},
              },
              'created_at': 1,
              'updated_at': 2,
            }),
          );
      final went = <Set<String>>[];
      final heard = db.notesDao.wentElsewhere.listen(went.add);
      addTearDown(heard.cancel);

      await db.transaction(() async {
        await db.notesDao.updateNoteWithOutbox(
          'pier',
          data: Value(
            jsonEncode({
              'content': {'json': null, 'html': '', 'md': 'High tide'},
            }),
          ),
          localUpdatedAtNs: 3,
          enqueue: true,
        );
        if (!sent) {
          await db.outboxDao.letNoteRest('pier', nowEpochSeconds: 1 << 40);
        }
      });
      await (sent ? app.engine.drainNow() : app.engine.reconcileNow());
      for (var i = 0; i < 200 && server.getNotes().isEmpty; i++) {
        await pumpEventQueue();
      }

      final there = server.getNotes().single;
      check(there['title']).equals('Pier plan (conflict copy)');
      check(jsonEncode(there['data'])).contains('High tide');
      check(went).deepEquals([
        {'pier'},
      ]);
      for (var i = 0; i < 50; i++) {
        await pumpEventQueue();
      }
      final row = await db.select(db.notes).getSingle();
      check(row.id).equals(there['id'] as String);
      check(jsonEncode(noteRowToServer(row)['data'])).contains('High tide');
      check((await db.notesDao.copyLeftOf('pier'))?.id).equals(row.id);
    });
  }
}
