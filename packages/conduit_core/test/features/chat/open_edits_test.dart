import 'package:checks/checks.dart';
import 'package:conduit_core/database/app_database.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart';
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/providers/open_edits.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:drift/drift.dart' show driftRuntimeOptions;
import 'package:drift/native.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

class _Epoch extends Notifier<Object> {
  @override
  Object build() => Object();
}

final _epoch = NotifierProvider<_Epoch, Object>(_Epoch.new);

void main() {
  late AppDatabase database;
  late ComposerDraftStore store;

  final warned = driftRuntimeOptions.dontWarnAboutMultipleDatabases;
  setUpAll(() => driftRuntimeOptions.dontWarnAboutMultipleDatabases = true);
  tearDownAll(
    () => driftRuntimeOptions.dontWarnAboutMultipleDatabases = warned,
  );

  final session = Object();

  setUp(() {
    database = AppDatabase(NativeDatabase.memory());
    addTearDown(database.close);
    store = ComposerDraftStore(database);
  });

  ComposerDraftContext box(
    String scope,
    String chatId, {
    bool temporary = false,
    Object? of,
  }) => (
    owner: (
      backend: 'account',
      account: 'tides',
      principal: 'ada',
      session: of ?? session,
    ),
    scope: scope,
    chatId: chatId,
    store: temporary ? null : store,
    temporary: temporary,
  );

  /// A run of the app.
  ProviderContainer app() {
    final app = ProviderContainer(
      overrides: [
        openWebUiAuthSessionEpochProvider.overrideWith((ref) => ref.watch(_epoch)),
        primaryAccountKindProvider.overrideWithValue(
          PrimaryAccountKind.openWebUi,
        ),
      ],
    );
    addTearDown(app.dispose);
    app.read(_epoch.notifier).state = session;
    return app;
  }
  OpenEdits run() => app().read(openEditsProvider.notifier);

  Future<Map<String, String>> leftIn(ComposerDraftContext box) async {
    await pumpEventQueue();
    final edits = run();
    await edits.bring(box);
    return {
      for (final MapEntry(:key, :value) in edits.of(box).entries)
        key: value.words,
    };
  }

  for (final (scope, chatId) in [
    ('hermes:owner', 'chat'),
    ('channel:reef', 'reef'),
  ]) {
    test('edits in $scope outlast the app, each with its message', () async {
      final reef = box(scope, chatId);
      final edits = run()
        ..type(reef, 'm1', 'Low ti')
        ..type(reef, 'm1', 'Low tide at seven')
        ..type(reef, 'm2', 'High tide');
      check(await leftIn(reef)).deepEquals({
        'm1': 'Low tide at seven',
        'm2': 'High tide',
      });
      edits
        ..forget(reef, 'm1')
        ..saving(reef, 'm2', 'High tide at one');
      check(await leftIn(reef)).deepEquals({'m2': 'High tide at one'});
      edits.refused(reef, 'm2');
      check(edits.of(reef)['m2']).equals(
        (words: 'High tide at one', saving: false),
      );
      // Typed in since: that one is not what was saved.
      edits
        ..saving(reef, 'm2', 'High tide at one')
        ..type(reef, 'm2', 'High tide at two')
        ..taken(reef, 'm2');
      check(await leftIn(reef)).deepEquals({'m2': 'High tide at two'});
      edits
        ..saving(reef, 'm2', 'High tide at two')
        ..taken(reef, 'm2');
      check(await leftIn(reef)).isEmpty();
    });
  }

  test('what an earlier run left is not lost under what is typed first', () async {
    final reef = box('channel:reef', 'reef');
    run().type(reef, 'm1', 'Low tide at seven');
    await pumpEventQueue();
    run().type(reef, 'm2', 'High tide');
    check(await leftIn(reef)).deepEquals({
      'm1': 'Low tide at seven',
      'm2': 'High tide',
    });
  });

  test('a temporary chat and another session have edits of their own', () async {
    final passing = box('chat', 'local:x', temporary: true);
    final edits = run()..type(passing, 'm1', 'Words');
    check(edits.of(passing)).length.equals(1);
    check(edits.of(box('chat', 'local:x', temporary: true, of: 'next')))
        .isEmpty();
    await pumpEventQueue();
    check(await database.select(database.composerDrafts).get()).isEmpty();
  });

  test('the end of the session forgets them here, not where they are stored', () async {
    final reef = box('channel:reef', 'reef');
    final container = app();
    final edits = container.read(openEditsProvider.notifier)
      ..type(reef, 'm1', 'Words');
    await pumpEventQueue();
    container.read(_epoch.notifier).state = Object();
    check(container.read(openEditsProvider)).isEmpty();
    edits.taken(reef, 'm1');
    check(await leftIn(reef)).deepEquals({'m1': 'Words'});
  });

  test('they go with their Hermes chat, and with its connection', () async {
    for (final goes in [
      () => database.composerDraftsDao.forgetHermesChat('owner', 'chat'),
      () => database.composerDraftsDao.clearHermes((owner) => owner == 'owner'),
    ]) {
      run().type(box('hermes:owner', 'chat'), 'm1', 'Words');
      await pumpEventQueue();
      check(await database.select(database.composerDrafts).get()).isNotEmpty();
      await goes();
      check(await database.select(database.composerDrafts).get()).isEmpty();
      database.composerDraftsDao.hermesChatIsBack(
        'owner',
        'chat',
        deletes: database.composerDraftsDao.hermesDeletes('owner', 'chat'),
      );
    }
  });
}
