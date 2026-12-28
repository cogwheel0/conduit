import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/database/mappers/note_mapper.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/notes/providers/notes_providers.dart';
import 'package:conduit_core/features/notes/utils/note_access.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

const _ren = User(
  id: 'ren',
  username: 'Ren',
  email: 'ren@example.test',
  role: 'user',
);

void main() {
  test(
    'the list knows the right to edit a shared note as it is stored',
    () async {
      final db = AppDatabase(NativeDatabase.memory());
      addTearDown(db.close);
      for (final (id, write) in [
        ('allowed', true),
        ('denied', false),
        ('unknown', null),
      ]) {
        await db
            .into(db.notes)
            .insert(
              serverToNoteRow(
                {
                  'id': id,
                  'user_id': 'rae',
                  'title': 'Rope list',
                  'data': {
                    'content': {'md': 'Two ropes'},
                  },
                  'write_access': ?write,
                  'created_at': 1,
                  'updated_at': 1,
                },
                readAccounts: [_ren.id],
              ),
            );
      }
      final container = ProviderContainer(
        overrides: [
          appDatabaseProvider.overrideWith((ref) => db),
          apiServiceProvider.overrideWithValue(null),
          isAuthenticatedProvider2.overrideWithValue(true),
          currentUserProvider2.overrideWithValue(_ren),
        ],
      );
      addTearDown(container.dispose);

      final notes = await container.read(notesListProvider.future);
      check({
        for (final note in notes)
          note.id: noteWriteAccess(note, accountId: _ren.id).name,
      }).deepEquals({
        'allowed': 'allowed',
        'denied': 'denied',
        'unknown': 'unknown',
      });
    },
  );
}
