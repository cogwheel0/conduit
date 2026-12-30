@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/auth/messages_on_their_way.dart';
import 'package:conduit_core/conduit_core.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';

/// A message that waits behind an answer in a window's chat, as the session of its Open
/// WebUI account ends by itself: it is in that chat's message box once the same person
/// has signed in, and is not sent.
void main() {
  late Directory storage;
  late InMemoryKeyValueStore preferences;
  late InMemorySecureKeyValueStore secrets;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late AccountsService accounts;
  late AuthService auth;
  late DirectFilesService files;
  late DraftItemsService items;
  late DraftsService drafts;
  late TurnsService turns;
  late StepClock clock;
  late String account;
  late Future<void> Function() stop;

  /// Completes once a session's end waits for a message on its way.
  Completer<void>? endWaits;

  const chatId = 'chat-heron';
  const words = r'Ask $Tides about herons';
  const before = 'Half a thought';
  const skill = ComposerMentionDto(
    start: 4,
    end: 10,
    id: 'tide-tables',
    label: 'Tides',
    kind: MentionKind.skill,
  );

  Future<void> start() async {
    runtime = await startTestCore(
      storage,
      preferences: preferences,
      secureStore: secrets,
      overrides: [
        messagesOnTheirWayProvider.overrideWithValue(
          MessagesOnTheirWay(
            pause: (limit) {
              if (endWaits case final waits? when !waits.isCompleted) {
                waits.complete();
              }
              return clock.pause(limit);
            },
          ),
        ),
      ],
    );
    final events = EventBus();
    final temporary = TemporaryChats();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${storage.path}/held')..createSync(),
    );
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      directFiles: files,
      temporary: temporary,
    );
    items = DraftItemsService(runtime.container);
    drafts = DraftsService(
      runtime.container,
      temporary: temporary,
      windowsPickModels: true,
      items: items,
    );
    turns
      ..keepsSent = drafts.keepSent
      ..draftItems = items;
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    auth = AuthService(runtime.container);
    stop = () async {
      stop = () async {};
      auth.dispose();
      accounts.dispose();
      await turns.dispose();
      await files.dispose();
      items.dispose();
      await runtime.dispose();
    };
  }

  Future<String> addAccount() async {
    final added = await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Marsh', url: owui.url),
        force: true,
      ),
    );
    return added.accounts.activeAccountId!;
  }

  setUp(() async {
    storage = Directory.systemTemp.createTempSync('waiting-session');
    addTearDown(() => storage.deleteSync(recursive: true));
    clock = StepClock();
    endWaits = null;
    preferences = InMemoryKeyValueStore();
    secrets = InMemorySecureKeyValueStore();
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bob@example.com': (
                id: 'user-bob',
                name: 'Bob',
                password: 'pw-bob',
              ),
            },
          )
          ..models = const ['harbor-model'];
    addTearDown(owui.close);
    owui.chats.seed(chatId, userId: 'user-ada');
    await start();
    addTearDown(() => stop());
    account = await addAccount();
  });

  /// Once the account's user is bound, its database is open for them.
  Future<AppDatabase> openedFor(String userId) async {
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    final opened = Completer<AppDatabase>();
    Future<void> look() async {
      final registry = await storage.getOpenWebUiRegistryStrict();
      final database = runtime.container.read(appDatabaseProvider);
      if (registry.account(account)?.userId == userId &&
          database != null &&
          !opened.isCompleted) {
        opened.complete(database);
      }
    }

    final watches = [
      runtime.container.listen<Object?>(
        openWebUiCertifiedDatabaseServerProvider,
        (_, _) => Future<void>.microtask(look),
        fireImmediately: true,
      ),
      runtime.container.listen<Object?>(
        appDatabaseProvider,
        (_, _) => Future<void>.microtask(look),
      ),
    ];
    final database = await opened.future;
    for (final watch in watches) {
      watch.close();
    }
    return database;
  }

  /// With a token: nothing is saved that could sign in again.
  Future<AppDatabase> signIn(String who) async {
    await clock.during(
      auth.loginWithApiKey(
        ApiKeyLogin(apiKey: owui.sessionFor('$who@example.com')),
      ),
    );
    return openedFor('user-$who');
  }

  /// The session ends as anything else is refused.
  Future<void> endSession() async {
    final ended = Completer<void>();
    final watch = runtime.container.listen(authStateManagerProvider, (_, next) {
      if (next.value?.status == AuthStatus.credentialError &&
          !ended.isCompleted) {
        ended.complete();
      }
    });
    final waits = endWaits = Completer<void>();
    owui.revokeSessions();
    runtime.container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.sessionRejected);
    await Future.any([ended.future, waits.future]);
    if (waits.isCompleted) clock.advance(MessagesOnTheirWay.limit);
    await ended.future;
    watch.close();
  }

  /// What was asked, once the person who is in now has asked something themselves in
  /// [id]: what waited would have gone before that.
  Future<List<String>> askedOnceTheyAsk(String? id) async {
    owui.chats.taskStarted = Completer<void>();
    await clock.during(
      turns.send(
        SendTurn(chatId: id, model: 'harbor-model', text: 'And terns?'),
      ),
    );
    await clock.during(owui.chats.taskStarted.future);
    return [
      for (final completion in owui.chats.completions)
        '${(completion['user_message'] as Map)['content']}',
    ];
  }

  Future<Draft> box([String? id = chatId]) =>
      clock.during(drafts.get(DraftRef(chatId: id)));

  /// Ada asks, and has [before] in the box; [words] wait behind the answer with a
  /// file. Then the session ends, and the answer after it.
  Future<void> waitsAsTheSessionEnds() async {
    await signIn('ada');
    final answer = owui.chats.holdStream = Completer<void>();
    owui.chats.taskStarted = Completer<void>();
    await clock.during(
      turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'harbor-model',
          text: 'And egrets?',
        ),
      ),
    );
    await clock.during(owui.chats.taskStarted.future);
    final queued = await clock.during(
      turns.queueAddStored(
        const QueueAdd(
          chatId: chatId,
          text: words,
          mentions: [skill],
          fileIds: ['up-1'],
        ),
      ),
    );
    check(queued.drafts).length.equals(1);
    check(queued.kept).isTrue();
    await clock.during(
      drafts.save(const DraftSave(chatId: chatId, text: before)),
    );
    await endSession();
    answer.complete();
    owui.chats.holdStream = null;
  }

  for (final (how, meanwhile) in [
    ('', () async {}),
    (
      ' after a restart',
      () async {
        await stop();
        await start();
      },
    ),
    (
      ' after another account was used',
      () async {
        final hers = account;
        account = await addAccount();
        await signIn('bob');
        check((await box()).text).isEmpty();
        await clock.during(accounts.switchTo(AccountRef(accountId: hers)));
        account = hers;
      },
    ),
  ]) {
    test('is in the box once, below what was there, for the same person$how, '
        'and is not sent', () async {
      await waitsAsTheSessionEnds();
      await meanwhile();
      await signIn('ada');
      for (var look = 0; look < 2; look++) {
        final draft = await box();
        check(draft.text).equals('$before\n\n$words');
        check(draft.mentions).isNotNull().deepEquals([
          skill.copyWith(
            start: skill.start + before.length + 2,
            end: skill.end + before.length + 2,
          ),
        ]);
        check(draft.items)
            .isNotNull()
            .single
            .has((item) => item.file?.fileId, 'file')
            .equals('up-1');
      }
      check(turns.queueGet(chatId).drafts).isEmpty();
      check(await askedOnceTheyAsk(chatId))
          .deepEquals(['And egrets?', 'And terns?']);
    });
  }

  test('is nowhere for somebody else who signs in there', () async {
    await waitsAsTheSessionEnds();
    final database = await signIn('bob');
    for (final id in [chatId, null]) {
      final draft = await box(id);
      check(draft.text).isEmpty();
      check(draft.items ?? const []).isEmpty();
      check(draft.mentions ?? const []).isEmpty();
    }
    check(turns.queueGet(chatId).drafts).isEmpty();
    check(await askedOnceTheyAsk(null))
        .deepEquals(['And egrets?', 'And terns?']);
    final stored = [
      for (final table in database.allTables)
        for (final row
            in await database
                .customSelect('SELECT * FROM "${table.actualTableName}"')
                .get())
          '${row.data}',
    ];
    check(stored).not((it) => it.any((row) => row.contains('about herons')));
  });
}
