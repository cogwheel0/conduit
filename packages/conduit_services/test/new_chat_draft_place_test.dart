import 'dart:async';
import 'dart:typed_data';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/user.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:drift/native.dart';
import 'package:fake_async/fake_async.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

/// The draft of a new chat on a host whose windows each show a model of their
/// own, as the Mac's do.
void main() {
  const account = Model(id: 'heron', name: 'Heron');
  final agent = hermesSyntheticModel();

  AppDatabase database() {
    final db = AppDatabase(NativeDatabase.memory());
    addTearDown(db.close);
    return db;
  }

  /// Signed in to an Open WebUI account whose storage is [accountDb], if any,
  /// with [libreChatDb] a LibreChat account's in charge.
  ({ProviderContainer container, DraftsService drafts}) start({
    AppDatabase? accountDb,
    AppDatabase? deviceDb,
    AppDatabase? libreChatDb,
    bool windowsPickModels = true,
    AppDatabase? Function(Ref ref)? storage,
    Object Function(Ref ref)? session,
    User? Function(Ref ref)? user,
    AuthNavigationState Function(Ref ref)? signIn,
  }) {
    final epoch = Object();
    final container = ProviderContainer(
      overrides: [
        appDatabaseProvider.overrideWith(storage ?? (_) => accountDb),
        directLocalDatabaseProvider.overrideWithValue(deviceDb ?? database()),
        libreChatDatabaseProvider.overrideWithValue(libreChatDb),
        activeLibreChatAccountProvider.overrideWithValue(null),
        openWebUiAccountAvailableProvider.overrideWithValue(accountDb != null),
        openWebUiAuthSessionEpochProvider.overrideWith(session ?? (_) => epoch),
        authNavigationStateProvider.overrideWith(
          signIn ??
              (_) => accountDb == null
                  ? AuthNavigationState.needsLogin
                  : AuthNavigationState.authenticated,
        ),
        activeServerProvider.overrideWith(
          (ref) async => accountDb == null
              ? null
              : const ServerConfig(
                  id: 'marsh',
                  name: 'Marsh',
                  url: 'https://marsh.example.test',
                ),
        ),
        currentUserProvider2.overrideWith(user ?? (_) => null),
        primaryAccountKindProvider.overrideWithValue(
          libreChatDb == null
              ? PrimaryAccountKind.openWebUi
              : PrimaryAccountKind.libreChat,
        ),
      ],
    );
    addTearDown(container.dispose);
    return (
      container: container,
      drafts: DraftsService(
        container,
        temporary: TemporaryChats(),
        windowsPickModels: windowsPickModels,
      ),
    );
  }

  void select(ProviderContainer container, Model? model) =>
      container.read(selectedModelProvider.notifier).set(model);

  Future<void> kept(
    AppDatabase db,
    String scope,
    String words, {
    int at = 1,
    String? recording,
  }) async {
    if (words.isNotEmpty) {
      await db.composerDraftsDao.saveDraft(
        scope: scope,
        chatId: '',
        content: words,
        updatedAt: at,
      );
    }
    if (recording == null) return;
    await db.composerRecordingsDao.create(
      id: recording,
      scope: scope,
      chatId: '',
      createdAt: at,
    );
    await db.composerRecordingsDao.append(recording, Uint8List(4));
    await db.composerRecordingsDao.append(recording, Uint8List(2));
  }

  Future<String> words(DraftsService drafts, [String? folder]) async =>
      (await drafts.get(DraftRef(folderId: folder))).text;

  Future<List<String>> recordings(DraftsService drafts) async {
    final ComposerDraftContext(:store, :scope) = await drafts.contextFor(
      null,
      null,
    );
    return store!.recordings.savedIds(scope, '');
  }

  test('is the same whatever model is selected as it is saved, read and '
      'cleared', () async {
    final (:container, :drafts) = start(accountDb: database());
    await container.read(activeServerProvider.future);
    for (final (saved, read) in [
      (agent, account),
      (account, agent),
      (agent, null),
    ]) {
      select(container, saved);
      await drafts.save(const DraftSave(text: 'Any herons?'));
      select(container, read);
      check(await words(drafts)).equals('Any herons?');
      await drafts.save(const DraftSave(text: ''));
      select(container, saved);
      check(await words(drafts)).isEmpty();
    }
  });

  test('has what was kept apart for Hermes models, too, each folder its '
      'own', () async {
    final db = database();
    await kept(db, 'new:', 'Any herons?');
    await kept(db, 'new:hermes:a:', 'Read the log', at: 2, recording: 'r1');
    await kept(db, 'new:hermes:b:', 'And the tides', at: 3);
    await kept(db, 'new:hermes:c:', '', recording: 'r2');
    await kept(db, 'new:hermes:a:garden', 'Water the ferns');
    final (:container, :drafts) = start(accountDb: db);
    await container.read(activeServerProvider.future);

    const all = 'Any herons?\n\nAnd the tides\n\nRead the log';
    // Asked by two windows at once.
    final (first, second) = await (words(drafts), words(drafts)).wait;
    check([first, second]).deepEquals([all, all]);
    check(await recordings(drafts)).unorderedEquals(['r1', 'r2']);
    check(await db.composerRecordingsDao.readPcm('r1')).length.equals(6);
    check(await words(drafts, 'garden')).equals('Water the ferns');

    // Sent: none of it comes back.
    await drafts.save(const DraftSave(text: ''));
    check(await words(drafts)).isEmpty();
    final left = await db.select(db.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals(['new:garden']);
  });

  test("of a LibreChat account takes over the ones kept in another account's "
      'storage, recordings and all', () async {
    final (from, to) = (database(), database());
    await kept(from, 'new:', 'Of the other account');
    await kept(from, 'new:hermes:a:', 'Read the log', recording: 'r1');
    final (:container, :drafts) = start(accountDb: from, libreChatDb: to);
    await container.read(activeServerProvider.future);

    check(await words(drafts)).equals('Read the log');
    check(await recordings(drafts)).deepEquals(['r1']);
    check(await to.composerRecordingsDao.readPcm('r1')).length.equals(6);
    check(await from.select(from.composerRecordings).get()).isEmpty();
    final left = await from.select(from.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals(['new:']);
  });

  test('moved, but not yet gone from where it was, is not brought '
      'again, whatever became of it', () async {
    final (from, to) = (database(), database());
    await kept(from, 'new:hermes:a:', 'Read the log', recording: 'r1');
    await from.customStatement(
      'CREATE TRIGGER stay BEFORE DELETE ON composer_drafts '
      "BEGIN SELECT RAISE(ABORT, 'stuck'); END",
    );
    final (:container, :drafts) = start(accountDb: from, libreChatDb: to);
    await container.read(activeServerProvider.future);

    check(await words(drafts)).equals('Read the log');
    check(await recordings(drafts)).deepEquals(['r1']);
    await drafts.save(const DraftSave(text: 'Read the tide table'));
    check(await words(drafts)).equals('Read the tide table');
    await drafts.save(const DraftSave(text: ''));
    await to.composerRecordingsDao.discard('r1');
    check(await words(drafts)).isEmpty();
    check(await recordings(drafts)).isEmpty();

    await from.customStatement('DROP TRIGGER stay');
    check(await words(drafts)).isEmpty();
    check(await from.select(from.composerDrafts).get()).isEmpty();
    check(await from.select(from.composerRecordings).get()).isEmpty();
  });

  for (final sameStorage in [true, false]) {
    test('that cannot be moved is read and saved where it was until it can, '
        '${sameStorage ? 'in one storage' : 'between two'}', () async {
      final from = database();
      final to = sameStorage ? from : database();
      await kept(from, 'new:hermes:a:', 'Read the log');
      await to.customStatement(
        'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
        "WHEN new.scope = 'new:' BEGIN SELECT RAISE(ABORT, 'full'); END",
      );
      final (:container, :drafts) = start(
        accountDb: from,
        libreChatDb: sameStorage ? null : to,
      );
      await container.read(activeServerProvider.future);

      check(await words(drafts)).equals('Read the log');
      await drafts.save(const DraftSave(text: 'Read the log twice'));
      check(await words(drafts)).equals('Read the log twice');

      await to.customStatement('DROP TRIGGER full');
      check(await words(drafts)).equals('Read the log twice');
      final left = await to.select(to.composerDrafts).get();
      check(left.map((row) => row.scope)).deepEquals(['new:']);
      await drafts.save(const DraftSave(text: ''));
      check(await words(drafts)).isEmpty();
    });
  }

  test('has what was kept on the device before an account was signed in to, '
      'too', () async {
    final (device, db) = (database(), database());
    await kept(device, 'new:hermes:a:', 'Read the log', recording: 'r1');
    await kept(device, 'new:', 'Of no account');
    await kept(db, 'new:hermes:a:', 'And the tides');
    final (:container, :drafts) = start(accountDb: db, deviceDb: device);
    await container.read(activeServerProvider.future);
    for (var i = 0; i < 2; i++) {
      check(await words(drafts)).equals('And the tides\n\nRead the log');
      check(await recordings(drafts)).deepEquals(['r1']);
    }
    final left = await device.select(device.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals(['new:']);
  });

  test('is read once the sign-in has settled, which is no other '
      'account', () async {
    final db = database();
    await kept(db, 'new:', 'Any herons?');
    AppDatabase? opened;
    var (epoch, signIn) = (Object(), AuthNavigationState.loading);
    final (:container, :drafts) = start(
      accountDb: db,
      storage: (_) => opened,
      session: (_) => epoch,
      signIn: (_) => signIn,
    );
    Draft? read;
    final reading = drafts.get(const DraftRef()).then((draft) => read = draft);
    await pumpEventQueue();
    check(read).isNull();
    // Written before that, words are another account's.
    final early = await drafts.save(const DraftSave(text: 'Not for this one'));
    check(early.stored).isFalse();

    (epoch, signIn) = (Object(), AuthNavigationState.authenticated);
    final signedIn = start(accountDb: db, storage: (_) => null).drafts;
    await check(
      because: 'its storage is not open yet',
      signedIn.get(const DraftRef()),
    ).throws<RpcError>();

    opened = db;
    container
      ..invalidate(appDatabaseProvider)
      ..invalidate(openWebUiAuthSessionEpochProvider)
      ..invalidate(authNavigationStateProvider);
    await reading;
    check(read!.text).equals('Any herons?');
    check(read!.stored).isTrue();
  });

  test('is not waited for longer than three seconds, and then not said to be '
      'empty', () {
    fakeAsync((time) {
      final (container: _, :drafts) = start(
        accountDb: database(),
        storage: (_) => null,
        signIn: (_) => AuthNavigationState.loading,
      );
      Object? failure;
      unawaited(
        drafts
            .get(const DraftRef())
            .then<void>((_) {}, onError: (Object error) => failure = error),
      );
      time.elapse(const Duration(milliseconds: 2900));
      check(failure).isNull();
      time.elapse(const Duration(milliseconds: 200));
      check(failure)
          .isA<RpcError>()
          .has((error) => error.code, 'code')
          .equals(ConduitErrorCodes.timeout);
    });
  });

  test("takes nothing of another account's that comes into use as it is "
      'moved', () async {
    final (first, second) = (database(), database());
    await kept(first, 'new:hermes:a:', 'Read the log');
    await kept(second, 'new:hermes:a:', 'Not for the first account');
    var (opened, epoch) = (first, Object());
    late ProviderContainer container;
    final DraftsService drafts;
    (:container, :drafts) = start(
      accountDb: first,
      storage: (_) => opened,
      session: (_) => epoch,
      // Read as the draft's place is told: the account changes right after.
      user: (_) {
        if (identical(opened, first)) {
          scheduleMicrotask(() {
            (opened, epoch) = (second, Object());
            container
              ..invalidate(appDatabaseProvider)
              ..invalidate(openWebUiAuthSessionEpochProvider);
          });
        }
        return null;
      },
    );
    await container.read(activeServerProvider.future);

    await check(words(drafts)).throws<RpcError>();
    for (final (db, text) in [
      (first, 'Read the log'),
      (second, 'Not for the first account'),
    ]) {
      final row = (await db.select(db.composerDrafts).get()).single;
      check((row.scope, row.content)).equals(('new:hermes:a:', text));
    }
    // Asked again, it is the account in use's.
    check(await words(drafts)).equals('Not for the first account');
  });

  test('without an account is kept on the device, also when it is asked for '
      'before that is known', () async {
    final device = database();
    await kept(device, 'new:hermes:a:', 'Read the log');
    final (container: _, :drafts) = start(deviceDb: device);
    check(await words(drafts)).equals('Read the log');
    await drafts.save(const DraftSave(text: 'Any herons?'));
    check(await words(drafts)).equals('Any herons?');
  });

  test("stays where the app's own message box keeps it, on a host that shows "
      'that', () async {
    final db = database();
    await kept(db, 'new:hermes:a:', 'Read the log');
    final (:container, :drafts) = start(
      accountDb: db,
      windowsPickModels: false,
    );
    await container.read(activeServerProvider.future);
    select(container, account);
    check(await words(drafts)).isEmpty();
    final left = await db.select(db.composerDrafts).get();
    check(left.map((row) => row.scope)).deepEquals(['new:hermes:a:']);
  });
}
