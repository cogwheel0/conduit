@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_manager.dart'
    show DatabaseManager;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart' show NativeDatabase;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';

/// Changing the password ends the session (Open WebUI ends every session of
/// the account), and nothing stored here for the account goes with it: a
/// draft, and a note whose edit has not reached the server with that edit
/// waiting to be sent, are there when the account signs in again with the
/// new password, and the edit is then sent. Signing out of the account, which the user asks for, still
/// removes them.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late Completer<void> heldDrains;
  late bool drainsPass;
  late AccountsService accounts;
  late AuthService auth;
  late ProfileService profile;
  late DraftsService drafts;
  late NotesService notes;
  late String account;

  Future<void> signIn(String password) async {
    final signedIn = await auth.loginWithPassword(
      PasswordLogin(username: 'ada@example.com', password: password),
    );
    expect(signedIn.isAuthenticated, isTrue);
  }

  setUp(() async {
    temporary = Directory.systemTemp.createTempSync('password-change-data');
    addTearDown(() => temporary.deleteSync(recursive: true));
    // This device's changes stay here until a test lets drains through
    // ([drainsPass]). A drain held until then stays held: let go once its
    // session has ended, it would put the change off to a later drain.
    heldDrains = Completer<void>();
    drainsPass = false;
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: () =>
          drainsPass ? Future<void>.value() : heldDrains.future,
    );
    addTearDown(runtime.dispose);
    addTearDown(() {
      if (!heldDrains.isCompleted) heldDrains.complete();
    });
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    accounts = AccountsService(runtime.container, events: EventBus());
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    profile = ProfileService(runtime.container, accounts: accounts);
    drafts = DraftsService(runtime.container, temporary: TemporaryChats());
    notes = NotesService(runtime.container);
    addTearDown(notes.close);

    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    account = added.accounts.activeAccountId!;
    await signIn('pw-ada');
  });

  File databaseFile() => File(
    '${temporary.path}/db/${DatabaseManager.fileNameFor(account)}.sqlite',
  );

  /// The account's database once it is open for the signed-in user.
  Future<AppDatabase> openDatabase() async {
    final opened = Completer<AppDatabase>();
    final watch = runtime.container.listen<AppDatabase?>(appDatabaseProvider, (
      _,
      database,
    ) {
      if (database != null && !opened.isCompleted) opened.complete(database);
    }, fireImmediately: true);
    final database = await opened.future.whenComplete(watch.close);
    await database.customSelect('SELECT 1').get();
    return database;
  }

  /// A draft for a new chat, and a note edited here whose edit waits in the
  /// outbox, not yet on the server. Returns the note's id.
  Future<String> writeUnsentWork() async {
    await openDatabase();
    final draft = await drafts.save(
      const DraftSave(text: 'Which pier has the tide gauge?'),
    );
    expect(draft.stored, isTrue);
    final made = await notes.save(
      const NoteSave(title: 'Harbour log', markdown: 'Low water at 06:10.'),
    );
    await notes.save(
      NoteSave(
        id: made.summary.id,
        title: 'Harbour log',
        markdown: 'Low water at 06:10. The gauge reads 1.2 m.',
      ),
    );
    return made.summary.id;
  }

  Future<Map<String, List<Map<String, Object?>>>> storedWork(
    AppDatabase database,
  ) async => {
    for (final (name, query) in const [
      ('drafts', 'SELECT scope, chat_id, content FROM composer_drafts'),
      (
        'notes',
        'SELECT id, title, data, dirty_title, dirty_data, server_updated_at '
            'FROM notes',
      ),
      ('outbox', 'SELECT seq, kind, chat_id, payload, status FROM outbox_ops'),
    ])
      name: [
        for (final row in await database.customSelect(query).get()) row.data,
      ],
  };

  test('a password change keeps the account\'s draft, note and unsent '
      'change, and they are sent after signing in again', () async {
    final noteId = await writeUnsentWork();
    final before = await storedWork(await openDatabase());
    expect(before['drafts'], hasLength(1));
    expect(before['notes'], hasLength(1));
    expect(before['outbox'], hasLength(1));

    final changed = await profile.changePassword(
      const PasswordChange(currentPassword: 'pw-ada', newPassword: 'pw-ada-2'),
    );
    expect(changed.failure, isNull);
    final status = await auth.status();
    expect(status.isAuthenticated, isFalse);
    expect(status.phase, AuthPhase.unauthenticated);
    // Signed out, the account's file still holds all of it. The app keeps
    // the file open, and its signed-out clean-up writes after the sign-out
    // returns: this second connection waits out such a write's lock.
    final onDisk = AppDatabase(
      NativeDatabase(
        databaseFile(),
        setup: (database) => database.execute('PRAGMA busy_timeout = 10000'),
      ),
    );
    expect(await storedWork(onDisk), before);
    await onDisk.close();

    // From here this device's changes go out as they would with no hold.
    drainsPass = true;
    await signIn('pw-ada-2');
    final database = await openDatabase();
    await database
        .customSelect(
          'SELECT COUNT(*) AS c FROM outbox_ops',
          readsFrom: {database.outboxOps},
        )
        .watchSingle()
        .firstWhere((row) => row.read<int>('c') == 0);
    final after = await storedWork(database);
    expect(after['drafts'], before['drafts']);
    expect(
      [for (final note in after['notes']!) (note['id'], note['title'])],
      [for (final note in before['notes']!) (note['id'], note['title'])],
    );
    final onServer = owui.notesOf('ada@example.com').getNoteById(noteId)!;
    expect(
      ((onServer['data'] as Map)['content'] as Map)['md'],
      'Low water at 06:10. The gauge reads 1.2 m.',
    );
  });

  test('signing out of the account removes its draft, note and unsent '
      'change', () async {
    await writeUnsentWork();
    expect(databaseFile().existsSync(), isTrue);

    final signedOut = await accounts.signOut(const AccountSignOut());

    expect(signedOut.outcome, AccountChangeOutcome.done);
    expect(signedOut.accounts.accounts, isEmpty);
    expect(databaseFile().existsSync(), isFalse);
  });
}
