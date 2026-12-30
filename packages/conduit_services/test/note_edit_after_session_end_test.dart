@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/daos/outbox_dao.dart' show OutboxStatus;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// A note edit whose push meets an ended session (Open WebUI answers 401)
/// keeps waiting instead of being parked; once the saved credentials sign
/// in again, the next drain sends it, and a later edit of the same note
/// goes with it.
void main() {
  test('a note edit refused because the session ended is sent after the '
      'next sign-in, with a later edit of the same note', () async {
    final temporary = Directory.systemTemp.createTempSync('note-session-end');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final notes = NotesService(runtime.container);
    addTearDown(notes.close);

    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    expect(signedIn.isAuthenticated, isTrue);
    final opened = Completer<AppDatabase>();
    final watch = runtime.container.listen<AppDatabase?>(appDatabaseProvider, (
      _,
      database,
    ) {
      if (database != null && !opened.isCompleted) opened.complete(database);
    }, fireImmediately: true);
    final database = await opened.future.whenComplete(watch.close);

    final made = await notes.save(
      const NoteSave(title: 'Harbour log', markdown: 'Low water at 06:10.'),
    );
    final noteId = made.summary.id;

    // The edit's push reaches the server, which ends every session of the
    // account before it checks this one.
    final release = Completer<void>();
    owui.holdNoteUpdates = release.future;
    await notes.save(
      NoteSave(
        id: noteId,
        title: 'Harbour log',
        markdown: 'Low water at 06:10. The gauge reads 1.2 m.',
      ),
    );
    await owui.noteUpdateHeld.future;
    owui.revokeSessions();
    owui.holdNoteUpdates = null;
    release.complete();

    final answered = await database
        .select(database.outboxOps)
        .watch()
        .map((ops) => ops.where((op) => op.lastError != null))
        .firstWhere((ops) => ops.isNotEmpty);
    expect(answered.single.status, OutboxStatus.pending);
    expect(answered.single.attempts, 0);

    // The saved credentials sign in again, as for any session the server
    // ended.
    await runtime.container
        .read(authStateManagerProvider.notifier)
        .onTokenInvalidated();
    expect((await auth.status()).isAuthenticated, isTrue);

    await notes.save(
      NoteSave(
        id: noteId,
        title: 'Harbour log',
        markdown: 'Low water at 06:10. The gauge reads 1.3 m.',
      ),
    );
    await database
        .select(database.outboxOps)
        .watch()
        .firstWhere((ops) => ops.isEmpty);
    final onServer = owui.notesOf('ada@example.com').getNoteById(noteId)!;
    expect(
      ((onServer['data'] as Map)['content'] as Map)['md'],
      'Low water at 06:10. The gauge reads 1.3 m.',
    );
  });

  test('an open note is not saved into the notes of somebody else who signs in '
      'to the account', () async {
    final temporary = Directory.systemTemp.createTempSync('note-session-end');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    final accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    final notes = NotesService(runtime.container);
    addTearDown(notes.close);

    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final signedIn = await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    expect(signedIn.isAuthenticated, isTrue);
    final opened = Completer<AppDatabase>();
    final watch = runtime.container.listen<AppDatabase?>(appDatabaseProvider, (
      _,
      database,
    ) {
      if (database != null && !opened.isCompleted) opened.complete(database);
    }, fireImmediately: true);
    final database = await opened.future.whenComplete(watch.close);

    final made = await notes.save(
      const NoteSave(title: 'Harbour log', markdown: 'Low water at 06:10.'),
    );
    final noteId = made.summary.id;
    owui.revokeSessions();
    await auth.loginWithPassword(
      const PasswordLogin(username: 'bob@example.com', password: 'pw-bob'),
    );
    final his = Completer<void>();
    final opens = runtime.container.listen<AppDatabase?>(appDatabaseProvider, (
      _,
      now,
    ) {
      if (now != null && !identical(now, database) && !his.isCompleted) {
        his.complete();
      }
    }, fireImmediately: true);
    await his.future.whenComplete(opens.close);

    // The window still has the note open, and saves what was typed in it.
    await expectLater(
      notes.save(
        NoteSave(
          id: noteId,
          title: 'Harbour log',
          markdown: 'Low water at 06:10. The gauge reads 1.2 m.',
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (error) => error.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
    expect(
      await runtime.container
          .read(appDatabaseProvider)!
          .select(runtime.container.read(appDatabaseProvider)!.notes)
          .get(),
      isEmpty,
    );
  });
}
