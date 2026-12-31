@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/auth/api_auth_interceptor.dart'
    show AuthFailureKind;
import 'package:conduit_core/auth/auth_state_manager.dart';
import 'package:conduit_core/database/app_database.dart' show AppDatabase;
import 'package:conduit_core/database/database_manager.dart'
    show DatabaseOpenDeferred;
import 'package:conduit_core/database/database_provider.dart';
import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show AuthNavigationState, currentUserProvider2;
import 'package:conduit_core/features/chat/composer/composer_draft_context.dart'
    show composerDraftContextProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart'
    show ComposerDraftStore;
import 'package:conduit_core/features/chat/composer/draft_items.dart'
    show draftItemsProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend, isChatStreamingProvider;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart';
import 'package:conduit_core/features/chat/realtime_call/chat_bridge_call_host.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/chat/voice_mode/voice_call_account.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show DirectModelId;
import 'package:conduit_core/features/librechat/providers/librechat_composer_providers.dart'
    show libreChatUploadedFilesProvider;
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart'
    show
        libreChatApiServiceProvider,
        libreChatDatabaseManagerProvider,
        libreChatDatabaseProvider;
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/ports/log_sink.dart';
import 'package:conduit_core/ports/secure_key_value_store.dart';
import 'package:conduit_core/ports/share_staging_port.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show accountChangeStopRepliesProvider;
import 'package:conduit_core/providers/primary_account_providers.dart'
    show libreChatAuthNavigationStateProvider;
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/services/share_staging_cleanup.dart'
    show keptFilesDirectoryName;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Says when all of it is to be deleted, as a sign-out of everything does. That
/// sign-out then waits for the browser's cookies, which [holdsCookies] holds.
final class _Secrets extends InMemorySecureKeyValueStore {
  final deleted = Completer<void>();
  Completer<void>? holdsCookies;
  final cookiesAsked = Completer<void>();
  bool fails = false;
  var _cookiesRead = false;

  /// Unread at first, the cookies are written anew as they are cleared.
  @override
  Future<String?> read({required String key}) async {
    if (key == kHermesDashboardCookiesKey && !_cookiesRead) {
      _cookiesRead = true;
      throw StateError('not now');
    }
    return super.read(key: key);
  }

  @override
  Future<void> deleteAll() async {
    if (!deleted.isCompleted) deleted.complete();
    if (fails) throw StateError('not deleted');
    await super.deleteAll();
  }

  @override
  Future<void> write({required String key, required String? value}) async {
    if (key == kHermesDashboardCookiesKey && holdsCookies != null) {
      if (!cookiesAsked.isCompleted) cookiesAsked.complete();
      await holdsCookies!.future;
    }
    return super.write(key: key, value: value);
  }
}

/// The errors that are logged.
final class _Log implements LogSink {
  static const _pullFailed = 'post-turn-pull-failed';

  final errors = <String>[];

  /// Once the pull after an answer has failed.
  final pullFailed = Completer<void>();

  @override
  bool get isVerbose => true;

  @override
  void write(
    LogLevel level,
    String message, {
    String? scope,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (level != LogLevel.error) return;
    errors.add(message);
    if (message.contains(_pullFailed) && !pullFailed.isCompleted) {
      pullFailed.complete();
    }
  }
}

/// Has a folder for the drafts' copies of files.
final class _KeptIn extends NoNativeShareStaging {
  const _KeptIn(this.root);

  final Directory root;

  @override
  Future<Directory?> keptRoot() async => root;
}

/// A message that waits behind an answer, as that answer is stopped to leave
/// the account. Leaving can take a while from there (another server is asked
/// for a sign-in), with the account still in charge.
void main() {
  const chatId = 'chat-kitchen';
  late CoreRuntime runtime;
  late _Secrets secrets;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late AccountsService accounts;
  late DraftsService drafts;
  late WaitingMessages waiting;
  late DirectFilesService files;
  late DraftItemsService items;

  /// Runs as the first queue is about to be stored.
  void Function()? keeping;
  late AuthService auth;
  late String ada;

  Future<void> inCharge(String account) => until(
    runtime.container,
    openWebUiCertifiedDatabaseServerProvider,
    (server) => server == account,
  );

  /// Adds the account of [user], and answers with its id.
  Future<String> signIn(String user) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: '$user@example.com', password: 'pw-$user'),
    );
    final account = (await accounts.list()).activeAccountId!;
    await inCharge(account);
    return account;
  }

  setUp(() async {
    keeping = null;
    final temporary = Directory.systemTemp.createTempSync('leave-account');
    addTearDown(() => temporary.deleteSync(recursive: true));
    Directory('${temporary.path}/$keptFilesDirectoryName').createSync();
    final before = ShareStagingPort.hostDefault;
    ShareStagingPort.hostDefault = _KeptIn(temporary);
    addTearDown(() => ShareStagingPort.hostDefault = before);
    secrets = _Secrets();
    runtime = await startTestCore(temporary, secureStore: secrets);
    addTearDown(runtime.dispose);
    owui =
        await FakeOwuiAuthServer.start(
            users: const {
              'ada@example.com': (
                id: 'user-ada',
                name: 'Ada',
                password: 'pw-ada',
              ),
              'bo@example.com': (id: 'user-bo', name: 'Bo', password: 'pw-bo'),
            },
          )
          ..models = const ['kettle-model'];
    addTearDown(owui.close);
    events = EventBus();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${temporary.path}/held')..createSync(),
    );
    addTearDown(files.dispose);
    turns = TurnsService(runtime.container, events, directFiles: files);
    addTearDown(turns.dispose);
    items = DraftItemsService(runtime.container);
    addTearDown(items.dispose);
    turns.draftItems = items;
    waiting = WaitingMessages(
      chats: () => turns.chatsAnAccountChangeEnds,
      copied: () {
        final asks = keeping;
        keeping = null;
        asks?.call();
        return turns.queuedCopiesMade();
      },
    );
    drafts = DraftsService(
      runtime.container,
      temporary: TemporaryChats(),
      windowsPickModels: true,
      items: items,
    );
    accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
      waiting: waiting,
    );
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    ada = await signIn('ada');
    owui.chats
      ..seed(chatId, userId: 'user-ada')
      ..holdStream = Completer<void>();
  });

  List<Object?> asked() => [
    for (final request in owui.chats.completions)
      (request['user_message'] as Map?)?['content'],
  ];

  Future<void> openChat() async {
    final app = runtime.container;
    app
        .read(activeConversationProvider.notifier)
        .set(await readSettled(app, loadConversationProvider(chatId).future));
  }

  /// Opens the chat in the app's own page and asks there.
  Future<({Future<void> answer})> ask([
    String question = 'Is the kettle on?',
  ]) async {
    final app = runtime.container;
    for (final kept in [
      app.listen(activeChatIdsProvider, (_, _) {}),
      app.listen(chatMessagesProvider, (_, _) {}),
      app.listen(chatDraftQueueProvider, (_, _) {}),
    ]) {
      addTearDown(kept.close);
    }
    await app.read(syncEngineProvider.notifier).pullChatNow(chatId);
    final models = await readSettled(app, modelsProvider.future);
    app.read(selectedModelProvider.notifier).set(models.single);
    await openChat();
    final first = durableSend(app, question, null);
    await owui.chats.taskStarted.future;
    await until(app, isChatStreamingProvider, (streaming) => streaming);
    return (answer: first);
  }

  /// A realtime call in the chat on screen, that has heard [words].
  ChatBridgeCallHost calling(List<String> words) {
    ChatBridgeCallHost make(Ref ref) {
      final account = VoiceCallAccount(
        ref,
        chat: ref.read(activeConversationProvider),
        onGone: () {},
      );
      ref.onDispose(account.close);
      return ChatBridgeCallHost(ref, onNotice: (_) {}, account: account);
    }

    final host = Provider(make);
    final call = ProviderContainer(
      parent: runtime.container,
      overrides: [host.overrideWith(make)],
    );
    addTearDown(call.dispose);
    final heard = call.read(host);
    for (final (index, said) in words.indexed) {
      heard.heard('$index', said);
    }
    return heard;
  }

  test("in the app's own chat, it stays there until it is asked for", () async {
    final app = runtime.container;
    final (answer: first) = await ask();
    final queue = app.read(chatDraftQueueProvider.notifier);
    check(queue.enqueue('And the lid?')).isNotNull();

    app.read(accountChangeStopRepliesProvider)();
    // Sent, or held.
    await until(
      app,
      chatDraftQueueProvider,
      (queues) => queues.every((queue) => queue.admissionFailed),
    );
    await first;
    check(asked()).deepEquals(['Is the kettle on?']);
    check(app.read(chatDraftQueueProvider).single.drafts.single.text)
        .equals('And the lid?');

    // The account was not left after all.
    owui.chats.taskStarted = Completer<void>();
    queue.retryAdmission();
    await owui.chats.taskStarted.future;
    await until(app, isChatStreamingProvider, (streaming) => !streaming);
    check(asked()).deepEquals(['Is the kettle on?', 'And the lid?']);
  });

  test("in the app's own chat, it is in the message box again with its "
      'account', () async {
    final app = runtime.container;
    app.read(draftItemsProvider);
    final bo = await signIn('bo');
    final switcher = app.read(primaryAccountSwitcherProvider);
    await switcher.switchOpenWebUi(ada);
    await inCharge(ada);
    final (answer: first) = await ask();
    final queue = app.read(chatDraftQueueProvider.notifier)
      ..enqueue('And the lid?');
    app
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'n1', displayName: 'Tea times');
    queue.enqueue('Then pour.');
    calling(['How hot is it?', 'And the cups?']);

    await switcher.switchOpenWebUi(bo, force: true);
    await inCharge(bo);
    await first;
    check(app.read(chatDraftQueueProvider)).isEmpty();
    check(app.read(contextAttachmentsProvider)).isEmpty();

    await switcher.switchOpenWebUi(ada);
    await inCharge(ada);
    await openChat();
    final box = app.read(composerDraftContextProvider);
    final words = jsonDecode((await box.store!.read(box.scope, chatId))!);
    check((words as Map)['text'])
        .equals('And the lid?\n\nThen pour.\n\nHow hot is it?\n\nAnd the cups?');
    await until(app, contextAttachmentsProvider, (held) => held.isNotEmpty);
    check(app.read(contextAttachmentsProvider).single.displayName)
        .equals('Tea times');
    check(asked()).deepEquals(['Is the kettle on?']);
  });

  /// The server ends Ada's session, with nothing saved that signs in again.
  Future<void> sessionEnds() async {
    owui
      ..revokeSessions()
      ..changePassword('ada@example.com', 'pw-ada-new');
    runtime.container
        .read(authStateManagerProvider.notifier)
        .onAuthIssue(AuthFailureKind.sessionRejected);
    await until(
      runtime.container,
      authStateManagerProvider,
      (auth) => auth.value?.status == AuthStatus.credentialError,
    );
    owui.changePassword('ada@example.com', 'pw-ada');
  }

  test('a draft says which stored ones it is of', () async {
    Future<void> signsIn(String user) async {
      await sessionEnds();
      await auth.loginWithPassword(
        PasswordLogin(username: '$user@example.com', password: 'pw-$user'),
      );
      await inCharge(ada);
    }

    await drafts.save(DraftSave(text: 'High tide?', account: ada));
    final before = await drafts.get(const DraftRef());
    check(before.text).equals('High tide?');
    check(before.keptIn).isNotNull().isNotEmpty();

    await signsIn('ada');
    final again = await drafts.get(const DraftRef());
    check((again.text, again.keptIn)).equals(('High tide?', before.keptIn));

    await signsIn('bo');
    final other = await drafts.get(const DraftRef());
    check(other.text).equals('');
    check(other.keptIn).isNotNull().not((it) => it.equals(before.keptIn!));
  });

  test("a draft is its account's, or nobody's: without a session it is "
      "neither stored with this device's own nor read from there", () async {
    final device = ComposerDraftStore(
      runtime.container.read(directLocalDatabaseProvider),
    );
    await device.save('new:', '', 'A note of nobody');
    await drafts.save(DraftSave(text: 'High tide?', account: ada));
    // One of its chats, too.
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    const ofChat = DraftRef(chatId: chatId);
    await drafts.save(
      DraftSave(chatId: chatId, text: 'And the lid?', account: ada),
    );
    await sessionEnds();

    Future<void> refused(Future<Object?> Function() asked) =>
        check(asked()).throws<RpcError>(
          (it) => it
              .has((error) => error.code, 'code')
              .equals(ConduitErrorCodes.sessionExpired),
        );
    await refused(
      () => drafts.save(DraftSave(text: 'High tide, or low?', account: ada)),
    );
    await refused(() => drafts.get(const DraftRef()));
    await refused(() => drafts.get(ofChat));
    check(await device.read('new:', '')).equals('A note of nobody');

    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await inCharge(ada);
    check((await drafts.get(const DraftRef())).text).equals('High tide?');
    check((await drafts.get(ofChat)).text).equals('And the lid?');
    await drafts.save(DraftSave(text: 'High tide, or low?', account: ada));
    check((await drafts.get(const DraftRef())).text)
        .equals('High tide, or low?');
    check(await device.read('new:', '')).equals('A note of nobody');
  });

  test("in the app's own chat, it waits there again once the same person has "
      'signed in after the session ended', () async {
    final app = runtime.container;
    final answer = owui.chats.holdStream!;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    calling(['How hot is it?']);
    await sessionEnds();

    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await inCharge(ada);
    await openChat();
    final waiting = Completer<ChatDraftQueue>();
    final watch = app.listen(activeChatDraftQueueProvider, (_, queue) {
      if (queue != null && queue.admissionFailed && !waiting.isCompleted) {
        waiting.complete(queue);
      }
    }, fireImmediately: true);
    addTearDown(watch.close);
    check([for (final draft in (await waiting.future).drafts) draft.text])
        .deepEquals(['And the lid?', 'How hot is it?']);
    check(asked()).deepEquals(['Is the kettle on?']);

    // Sent once the answer it waited for is there.
    final models = await readSettled(app, modelsProvider.future);
    app.read(selectedModelProvider.notifier).set(models.single);
    owui.chats.taskStarted = Completer<void>();
    app.read(chatDraftQueueProvider.notifier).retryAdmission();
    answer.complete();
    await app.read(syncEngineProvider.notifier).pullChatNow(chatId);
    await owui.chats.taskStarted.future;
    check(asked())
        .deepEquals(['Is the kettle on?', 'And the lid?\n\nHow hot is it?']);
  });

  test("in the app's own chat, somebody else who signs in there after the "
      'session ended never has it', () async {
    final app = runtime.container;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    await sessionEnds();
    await auth.loginWithPassword(
      const PasswordLogin(username: 'bo@example.com', password: 'pw-bo'),
    );
    await inCharge((await accounts.list()).activeAccountId!);
    check(app.read(currentUserProvider2)?.id).equals('user-bo');
    await pumpEventQueue();
    check(app.read(chatDraftQueueProvider).single.account).not(
      (it) => it.equals(
        chatDraftQueueAccount(app.read, ChatDraftQueueChat.openWebUi),
      ),
    );
  });

  test("in the app's own chat, it does not come back after a sign-out that "
      'keeps the server', () async {
    final app = runtime.container;
    final answer = owui.chats.holdStream!;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    answer.complete();
    await app.read(signOutCoordinatorProvider).signOut(keepServerDetails: true);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await inCharge((await accounts.list()).activeAccountId!);
    await openChat();
    await pumpEventQueue();
    check(app.read(activeChatDraftQueueProvider)).isNull();
  });

  test("in the app's own chat, it is there again after a sign-out of "
      'everything that gave way to signing in', () async {
    final app = runtime.container;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    await sessionEnds();
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    await until(
      app,
      authStateManagerProvider,
      (auth) => auth.value?.status == AuthStatus.loading,
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await signingOut;
    await inCharge(ada);
    await openChat();
    check([
      for (final queue in app.read(chatDraftQueueProvider))
        (
          queue.account ==
              chatDraftQueueAccount(app.read, ChatDraftQueueChat.openWebUi),
          queue.admissionFailed,
          [for (final draft in queue.drafts) draft.text].join(),
        ),
    ]).deepEquals([(true, true, 'And the lid?')]);
  });

  test("in the app's own chat, it does not come back when signing in overtook "
      'a sign-out of everything that had deleted all by then', () async {
    final app = runtime.container;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    await sessionEnds();
    final cookies = secrets.holdsCookies = Completer<void>();
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    await secrets.deleted.future;
    await secrets.cookiesAsked.future;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await inCharge((await accounts.list()).activeAccountId!);
    check(app.read(currentUserProvider2)?.id).equals('user-ada');
    check(app.read(chatDraftQueueProvider)).isEmpty();
    // What the new sign-in has wait is its own, and stays.
    owui.chats
      ..taskStarted = Completer<void>()
      ..holdStream = Completer<void>();
    unawaited((await ask('Still on?')).answer);
    check(app.read(chatDraftQueueProvider.notifier).enqueue('Which lid?'))
        .isNotNull();
    cookies.complete();
    await signingOut;
    await pumpEventQueue();
    check([
      for (final queue in app.read(chatDraftQueueProvider))
        for (final draft in queue.drafts) draft.text,
    ]).deepEquals(['Which lid?']);
  });

  Future<AppDatabase> openDatabase() async {
    final opened = Completer<AppDatabase>();
    final watch = runtime.container.listen(appDatabaseProvider, (_, db) {
      if (db != null && !opened.isCompleted) opened.complete(db);
    }, fireImmediately: true);
    addTearDown(watch.close);
    return opened.future;
  }

  final pendingWipes = {
    PreferenceKeys.pendingAccountDatabaseWipe,
    PreferenceKeys.libreChatPendingDatabaseWipe,
    PreferenceKeys.pendingDeviceDatabaseWipe,
  };

  test('what the accounts kept here is gone when signing in overtook a '
      'sign-out of everything, and marked to go from its first moment on', () async {
    final app = runtime.container;
    await ask();
    final before = await openDatabase();
    check(await before.chatsDao.getChat(chatId)).isNotNull();
    final device = app.read(directLocalDatabaseProvider);
    await device.customStatement('CREATE TABLE tides (at TEXT)');
    await sessionEnds();
    final cookies = secrets.holdsCookies = Completer<void>();
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    await secrets.deleted.future;
    // Should the app end here, the next start deletes them.
    check(pendingWipes.where(PreferencesStore.containsKey).toSet())
        .deepEquals(pendingWipes);
    check(
      app.read(databaseManagerProvider).openForServerIdIfReady(ada),
    ).isA<DatabaseOpenDeferred>();
    await secrets.cookiesAsked.future;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await inCharge((await accounts.list()).activeAccountId!);
    final after = await openDatabase();
    check(after).not((it) => it.identicalTo(before));
    check(await after.chatsDao.getChat(chatId)).isNull();
    // The browser's data is still being cleared, and may be for long.
    check(cookies.isCompleted).isFalse();
    check(
      await app
          .read(directLocalDatabaseProvider)
          .customSelect("SELECT 1 FROM sqlite_master WHERE name = 'tides'")
          .get(),
    ).isEmpty();
    cookies.complete();
    await signingOut;
    check(pendingWipes.where(PreferencesStore.containsKey)).isEmpty();
    check(await openDatabase()).identicalTo(after);
  });

  test('what the accounts kept here is gone, too, when something else could '
      'not be deleted', () async {
    final app = runtime.container;
    await ask();
    app.read(chatDraftQueueProvider.notifier).enqueue('And the lid?');
    final before = await openDatabase();
    await sessionEnds();
    secrets.fails = true;
    final cookies = secrets.holdsCookies = Completer<void>();
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    await secrets.deleted.future;
    await secrets.cookiesAsked.future;
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    cookies.complete();
    await signingOut;
    await inCharge((await accounts.list()).activeAccountId!);
    final after = await openDatabase();
    check(after).not((it) => it.identicalTo(before));
    check(await after.chatsDao.getChat(chatId)).isNull();
    check(app.read(chatDraftQueueProvider)).isEmpty();
    check(pendingWipes.where(PreferencesStore.containsKey)).isEmpty();
  });

  test('a sign-out of everything that gave way leaves no mark', () async {
    final app = runtime.container;
    await ask();
    await sessionEnds();
    final signingOut = app
        .read(signOutCoordinatorProvider)
        .signOut(keepServerDetails: true);
    await until(
      app,
      authStateManagerProvider,
      (auth) => auth.value?.status == AuthStatus.loading,
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    await signingOut;
    await inCharge(ada);
    check(pendingWipes.where(PreferencesStore.containsKey)).isEmpty();
    final database = await openDatabase();
    check(await database.chatsDao.getChat(chatId)).isNotNull();
  });

  group("in a window's chat", () {
    const chat = DraftRef(chatId: chatId);
    const note = ContextAttachmentDto(
      id: 'n1',
      kind: ContextAttachmentKind.note,
      name: 'Tea times',
      fileId: 'n1',
    );
    const list = ContextAttachmentDto(
      id: 'n2',
      kind: ContextAttachmentKind.note,
      name: 'Shopping',
      fileId: 'n2',
    );
    late String bo;
    late Completer<void> answer;

    /// Two messages wait behind an answer, the second with a note, and words
    /// are in the box.
    setUp(() async {
      bo = await signIn('bo');
      await accounts.switchTo(AccountRef(accountId: ada));
      await inCharge(ada);
      answer = owui.chats.holdStream!;
      await turns.send(
        const SendTurn(
          chatId: chatId,
          model: 'kettle-model',
          text: 'Is the kettle on?',
        ),
      );
      // The send can return first, while another drain of the outbox runs.
      await owui.chats.taskStarted.future;
      turns
        ..queueAdd(
          const QueueAdd(chatId: chatId, text: 'And the lid?', context: [note]),
        )
        ..queueAdd(
          const QueueAdd(
            chatId: chatId,
            text: 'Then pour.',
            fileIds: ['up-1'],
            context: [note],
          ),
        );
      await drafts.save(
        const DraftSave(chatId: chatId, text: 'Half a thought', items: []),
      );
    });

    Future<AccountChangeResult> leave({bool force = false}) =>
        accounts.switchTo(
          AccountRef(
            accountId: bo,
            force: force,
            askedOver: force ? ada : null,
          ),
        );

    Future<Draft> back() async {
      await accounts.switchTo(AccountRef(accountId: ada));
      await inCharge(ada);
      return drafts.get(chat);
    }

    List<String> queued() => [
      for (final draft in turns.queueGet(chatId).drafts) draft.text,
    ];

    ComposerMentionDto skill(int start) => ComposerMentionDto(
      start: start,
      end: start + 5,
      id: 'brewing',
      label: 'Brew',
      kind: MentionKind.skill,
    );

    test('they are in the message box again with the account, behind what was '
        'there, a note of both once, and what was picked in them', () async {
      turns.queueAdd(
        QueueAdd(chatId: chatId, text: r'With $Brew', mentions: [skill(5)]),
      );
      final asks = await leave();
      check(asks.outcome).equals(AccountChangeOutcome.blockedByActiveReply);
      check(asks.leaving)
          .equals(const AccountLeaving(answering: true, keepsQueued: true));
      check(queued())
          .deepEquals(['And the lid?', 'Then pour.', r'With <$brewing|Brew>']);
      check((await drafts.get(chat)).text).equals('Half a thought');

      final left = await leave(force: true);
      check(left.outcome).equals(AccountChangeOutcome.done);
      await inCharge(bo);
      final draft = await back();
      const all =
          'Half a thought\n\nAnd the lid?\n\nThen pour.\n\nWith \$Brew';
      check(draft.text).equals(all);
      check(draft.mentions)
          .isNotNull()
          .deepEquals([skill(all.length - 5)]);
      check(draft.items).isNotNull().deepEquals([
        const DraftItemDto(context: note),
        DraftItemDto(
          file: DraftFileDto(
            name: 'file',
            size: 0,
            fileId: 'up-1',
            destination: 'openWebUi',
            account: ada,
          ),
        ),
      ]);
      check(queued()).isEmpty();
      check(asked()).deepEquals(['Is the kettle on?']);
    });

    test('with no answer running, nobody is asked, and they are kept '
        'too', () async {
      await turns.stopAnswersAnAccountChangeEnds();
      final left = await leave();
      check(left.outcome).equals(AccountChangeOutcome.done);
      await inCharge(bo);
      check((await back()).text)
          .equals('Half a thought\n\nAnd the lid?\n\nThen pour.');
    });

    for (final again in [false, true]) {
      test('what a window saves while the account is being left does not take '
          'their place${again ? ', stored once more after it' : ''}', () async {
        await waiting.during(() async {
          await waiting.keep();
          final shown = await drafts.get(chat);
          check(shown.text).equals('Half a thought');
          check(shown.items).isNotNull().isEmpty();
          await drafts.save(
            DraftSave(
              chatId: chatId,
              text: r'Half a $Brew more',
              mentions: [skill(7)],
              items: const [DraftItemDto(context: list)],
            ),
          );
          if (again) await waiting.keep();
          await runtime.container
              .read(primaryAccountSwitcherProvider)
              .switchOpenWebUi(bo, force: true);
          await inCharge(bo);
        });
        final draft = await back();
        check(draft.text)
            .equals('Half a \$Brew more\n\nAnd the lid?\n\nThen pour.');
        check(draft.mentions).isNotNull().deepEquals([skill(7)]);
        check([
          for (final item in draft.items!)
            item.context?.name ?? item.file?.fileId,
        ]).deepEquals(['Shopping', 'Tea times', 'up-1']);
      });
    }

    test('an account that stays has its drafts and its queue as they '
        'were', () async {
      await waiting.during(() async {
        await waiting.keep();
        await drafts.save(
          DraftSave(
            chatId: chatId,
            text: r'Half a $Brew more',
            mentions: [skill(7)],
          ),
        );
        // The windows know of the box alone.
        check((await drafts.get(chat)).mentions)
            .isNotNull()
            .deepEquals([skill(7)]);
      });
      final draft = await drafts.get(chat);
      check(draft.text).equals(r'Half a $Brew more');
      check(draft.mentions).isNotNull().deepEquals([skill(7)]);
      check(draft.items).isNotNull().isEmpty();
      final stored = await drafts.contextFor(chatId, null);
      check(await stored.store!.read(stored.scope, chatId))
          .equals(r'Half a $Brew more');
      // What was picked, alone.
      check(await stored.store!.readItems(stored.scope, chatId))
          .length
          .equals(1);
      check(queued()).deepEquals(['And the lid?', 'Then pour.']);

      // They go out by themselves once the answer is over.
      check(turns.queueGet(chatId).admissionFailed).isFalse();
      owui.chats.taskStarted = Completer<void>();
      answer.complete();
      await owui.chats.taskStarted.future;
      check(asked())
          .deepEquals(['Is the kettle on?', 'And the lid?\n\nThen pour.']);
      check((await drafts.get(chat)).text).equals(r'Half a $Brew more');
    });

    for (final stays in [true, false]) {
      final (:end, :behind) = stays
          ? (end: 'the account stays', behind: '')
          : (end: 'it is left', behind: '\n\nAnd the lid?\n\nThen pour.');

      /// Has them in the draft while [work] runs, and then the account stays, or
      /// is left and used again.
      Future<Draft> beside(Future<void> Function() work) async {
        await waiting.during(() async {
          await waiting.keep();
          await work();
          if (stays) return;
          await runtime.container
              .read(primaryAccountSwitcherProvider)
              .switchOpenWebUi(bo, force: true);
          await inCharge(bo);
        });
        return stays ? drafts.get(chat) : back();
      }

      test('a message that could not go out meanwhile is in the box, too, when '
          '$end', () async {
        final draft = await beside(() async {
          final sent = await drafts.keepSent(
            const SendTurn(chatId: chatId, text: 'Milk?'),
          );
          await sent!.putBack();
          check((await drafts.get(chat)).text).startsWith('Half a thought');
        });
        check(draft.text).equals(
          stays
              ? 'Half a thought\n\nMilk?'
              : 'Half a thought\n\nMilk?$behind',
        );
      });

      test('what was sent from the box meanwhile is not in it again, when '
          '$end', () async {
        final draft = await beside(() async {
          final sent = await drafts.keepSent(
            const SendTurn(
              chatId: chatId,
              text: 'Half a thought',
              fromDraft: true,
            ),
          );
          await sent!.safe();
          check((await drafts.get(chat)).text).equals('');
        });
        check(draft.text).equals(behind.trimLeft());
        check(draft.items).isNotNull().length.equals(stays ? 0 : 2);
      });
    }

    /// There and back before the first change is over: no window has seen the
    /// other account, one of LibreChat if [libreChat].
    Future<void> thereAndBack({required bool libreChat}) async {
      FakeLibreChatChat? server;
      if (libreChat) {
        server = await FakeLibreChatChat.start();
        addTearDown(server.close);
        server.fake.addUser(email: 'bo@example.com', password: 'pw-bo');
      }
      final there = Completer<void>();
      final first = waiting.during(() async {
        if (server == null) {
          await leave(force: true);
          await inCharge(bo);
        } else {
          final signedIn =
              await LibreChatService(
                runtime.container,
                events: events,
                accounts: accounts,
              ).signIn(
                LibreChatSignIn(
                  url: server.url,
                  email: 'bo@example.com',
                  password: 'pw-bo',
                  force: true,
                ),
              );
          check(signedIn.outcome).equals(LibreChatSignInOutcome.signedIn);
        }
        there.complete();
        await pumpEventQueue();
      });
      await there.future;
      check(queued()).isEmpty();
      await accounts.switchTo(AccountRef(accountId: ada));
      await inCharge(ada);
      await first;
      await pumpEventQueue();
    }

    for (final libreChat in [false, true]) {
      final by = libreChat ? 'by way of LibreChat' : 'by way of another account';

      test('back before the change is over $by, they are in the draft, '
          'once', () async {
        await thereAndBack(libreChat: libreChat);
        const all = 'Half a thought\n\nAnd the lid?\n\nThen pour.';
        final draft = await drafts.get(chat);
        check(draft.text).equals(all);
        check(draft.items).isNotNull().length.equals(2);
        // The window has them now, and says what stays.
        await drafts.save(
          DraftSave(
            chatId: chatId,
            text: 'And the lid?',
            items: const [],
            returned: draft.returned,
          ),
        );
        final less = await drafts.get(chat);
        check(less.text).equals('And the lid?');
        check(less.items).isNotNull().isEmpty();
      });

      test('back before the change is over $by, a window that was not told of '
          'them stores its words beside them', () async {
        await thereAndBack(libreChat: libreChat);
        await drafts.save(
          const DraftSave(
            chatId: chatId,
            text: 'Half a thought more',
            items: [],
          ),
        );
        final draft = await drafts.get(chat);
        check(draft.text)
            .equals('Half a thought more\n\nAnd the lid?\n\nThen pour.');
        check(draft.items).isNotNull().length.equals(2);
      });
    }

    test('signed in to the same account anew meanwhile, they are in the draft, '
        'once: their queue went with the chat', () async {
      await waiting.during(() async {
        await waiting.keep();
        runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
        await pumpEventQueue();
        check(queued()).isEmpty();
      });
      check((await drafts.get(chat)).text)
          .equals('Half a thought\n\nAnd the lid?\n\nThen pour.');
    });

    test('one taken out of the queue while the account stays is not in the '
        'draft', () async {
      await waiting.during(() async {
        await waiting.keep();
        for (final draft in turns.queueGet(chatId).drafts) {
          turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: draft.id));
        }
      });
      check(queued()).isEmpty();
      check((await drafts.get(chat)).text).equals('Half a thought');
    });

    test('a file kept on this computer is there again, as a copy of the '
        "draft's own", () async {
      final direct = await DirectService(runtime.container).save(
        const DirectConnectionEdit(
          name: 'Shed',
          kind: DirectKind.openai,
          baseUrl: 'http://127.0.0.1:9',
          manualModelIds: ['shed-model'],
        ),
      );
      final model = await turns.modelForTurn(
        DirectModelId.encode(direct.connections.single.id, 'shed-model'),
      );
      final held = await files.hold(
        name: 'tides.txt',
        bytes: utf8.encode('Low at noon.'),
        model: model,
        chatId: chatId,
        chat: (await files.chatOf(chatId)).chat,
        contentType: 'text/plain',
        key: 'tides',
      );
      turns.queueAdd(
        QueueAdd(chatId: chatId, text: 'And these?', fileIds: [held.id]),
        model: model,
      );
      await leave(force: true);
      await inCharge(bo);
      final file = (await back()).items!
          .map((item) => item.file)
          .nonNulls
          .singleWhere((file) => file.name == 'tides.txt');
      check(file.fileId).isNull();
      check(file.destination).equals('device');
      final context = await drafts.contextFor(chatId, null);
      check(utf8.decode(await items.bytes(context, file.kept!)))
          .equals('Low at noon.');
      // What the queue held went with the account's chat.
      await inCharge(ada);
      await check(files.forTurn([held.id], model: model, chatId: chatId))
          .throws<RpcError>(
            (error) => error
                .has((e) => e.args['reason'], 'reason')
                .equals('heldFileGone'),
          );
    });

    for (final leaves in [true, false]) {
      final what = leaves
          ? 'that comes once its account is left is dropped, and no error'
          : 'that cannot be stored is an error in the log';
      test("the server's copy of a chat $what", () async {
        final app = runtime.container;
        for (final draft in turns.queueGet(chatId).drafts) {
          turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: draft.id));
        }
        final log = _Log();
        DebugLogger.sink = log;
        addTearDown(() => DebugLogger.sink = const NullLogSink());
        final database = app.read(appDatabaseProvider)!;
        final copy = owui.chats.holdChatReads = Completer<void>();
        answer.complete();
        await owui.chats.chatReadAsked.future;
        if (leaves) {
          await leave();
          await inCharge(bo);
          await database.close();
        } else {
          await database.customStatement(
            'CREATE TRIGGER full BEFORE UPDATE ON chats '
            "BEGIN SELECT RAISE(ABORT, 'full'); END",
          );
        }
        copy.complete();
        // The read that was asked for can be another's, before the pull is out.
        if (!leaves) await log.pullFailed.future;
        // Waits for what is still read.
        await turns.dispose();
        final failed = [
          for (final error in log.errors)
            if (error.contains(_Log._pullFailed)) error,
        ];
        check(failed).length.equals(leaves ? 0 : 1);
      });
    }

    test('one queued while the others are stored is kept, too', () async {
      keeping = () =>
          turns.queueAdd(const QueueAdd(chatId: chatId, text: 'Milk?'));
      await leave(force: true);
      await inCharge(bo);
      check((await back()).text)
          .equals('Half a thought\n\nAnd the lid?\n\nThen pour.\n\nMilk?');
    });

    test('one taken out while the others are stored does not keep the '
        'account', () async {
      final last = turns.queueGet(chatId).drafts.last.id;
      keeping = () => turns.queueRemove(
        QueueDraftRef(chatId: chatId, draftId: last),
      );
      final left = await leave(force: true);
      check(left.outcome).equals(AccountChangeOutcome.done);
      await inCharge(bo);
      check((await back()).text).equals('Half a thought\n\nAnd the lid?');
    });

    test('one queued while the others are stored, and not to be stored itself, '
        'keeps the account', () async {
      final app = runtime.container;
      await until(app, appDatabaseProvider, (database) => database != null);
      await pumpEventQueue();
      await app
          .read(appDatabaseProvider)!
          .customStatement(
            'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
            "BEGIN SELECT RAISE(ABORT, 'full'); END",
          );
      keeping = () =>
          turns.queueAdd(const QueueAdd(chatId: chatId, text: 'Milk?'));
      await check(leave(force: true)).throws<Object>();
      check(queued()).deepEquals(['And the lid?', 'Then pour.', 'Milk?']);
    });

    test('an account where one can\'t be stored is not left, and they go on '
        'waiting for their answer', () async {
      final app = runtime.container;
      await until(app, appDatabaseProvider, (database) => database != null);
      await pumpEventQueue();
      await app
          .read(appDatabaseProvider)!
          .customStatement(
            'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
            "BEGIN SELECT RAISE(ABORT, 'full'); END",
          );
      turns.queueAdd(const QueueAdd(chatId: chatId, text: 'Milk?'));
      await check(leave(force: true)).throws<Object>();
      check((await accounts.list()).activeAccountId).equals(ada);
      check(turns.answersAnAccountChangeEnds).isTrue();
      check(turns.queueGet(chatId).admissionFailed).isFalse();
      check((await drafts.get(chat)).text).equals('Half a thought');

      owui.chats.taskStarted = Completer<void>();
      answer.complete();
      await owui.chats.taskStarted.future;
      check(asked())
          .deepEquals(['Is the kettle on?', 'And the lid?\n\nThen pour.\n\nMilk?']);
    });

    test('of two chats, when the draft of one can\'t be stored, both go on '
        'waiting', () async {
      const other = 'chat-garden';
      owui.chats
        ..seed(other, userId: 'user-ada')
        ..taskStarted = Completer<void>()
        ..holdStream = Completer<void>();
      await turns.send(
        const SendTurn(chatId: other, model: 'kettle-model', text: 'Rain?'),
      );
      await owui.chats.taskStarted.future;
      final app = runtime.container;
      await until(app, appDatabaseProvider, (database) => database != null);
      await app
          .read(appDatabaseProvider)!
          .customStatement(
            'CREATE TRIGGER full BEFORE INSERT ON composer_drafts '
            "WHEN NEW.chat_id = '$other' "
            "BEGIN SELECT RAISE(ABORT, 'full'); END",
          );
      turns.queueAdd(const QueueAdd(chatId: other, text: 'And tomorrow?'));
      await check(leave(force: true)).throws<Object>();
      check((await drafts.get(chat)).text).equals('Half a thought');
      const both = 'And the lid?\n\nThen pour.';
      Future<void> nextAsked() {
        owui.chats.taskStarted = Completer<void>();
        return owui.chats.taskStarted.future;
      }

      var next = nextAsked();
      answer.complete();
      while (!asked().contains(both)) {
        await next;
        next = nextAsked();
      }
      // The other chat's answer runs still, so its message waits.
      check(asked()).deepEquals(['Is the kettle on?', 'Rain?', both]);
      final elsewhere = turns.queueGet(other);
      check(elsewhere.answering).isTrue();
      check([for (final draft in elsewhere.drafts) draft.text])
          .deepEquals(['And tomorrow?']);
    });

    test('signing out says that they are lost, with no answer running '
        'too', () async {
      final asks = await accounts.remove(AccountRef(accountId: ada));
      check(asks.leaving)
          .equals(const AccountLeaving(answering: true, losesQueued: true));
      await turns.stopAnswersAnAccountChangeEnds();
      final still = await accounts.remove(AccountRef(accountId: ada));
      check(still.outcome).equals(AccountChangeOutcome.blockedByActiveReply);
      check(still.leaving).equals(const AccountLeaving(losesQueued: true));
      check(queued()).isNotEmpty();
    });

    test('signing out of every account says so before any of them is gone, '
        'with no answer running too', () async {
      final profile = ProfileService(runtime.container, accounts: accounts);
      Future<void> asks(AccountLeaving about) async {
        final asked = await profile.signOutAll(const SignOutAll());
        check(asked.outcome).equals(AccountChangeOutcome.blockedByActiveReply);
        check(asked.leaving).equals(about);
        check((await accounts.list()).accounts.map((account) => account.id))
            .unorderedEquals([ada, bo]);
        check(queued()).deepEquals(['And the lid?', 'Then pour.']);
      }

      await asks(const AccountLeaving(answering: true, losesQueued: true));
      await turns.stopAnswersAnAccountChangeEnds();
      await asks(const AccountLeaving(losesQueued: true));

      final done = await profile.signOutAll(const SignOutAll(force: true));
      check(done.outcome).equals(AccountChangeOutcome.done);
      check((await accounts.list()).accounts).isEmpty();
      check(queued()).isEmpty();
      check(asked()).deepEquals(['Is the kettle on?']);
    });
  });

  test("in a window's chat of LibreChat, it is in the message box again, its "
      'file as one to attach again', () async {
    final app = runtime.container;
    final libreChat = LibreChatService(app, events: events, accounts: accounts);
    late FakeLibreChatChat server;
    late String account;
    for (final user in ['bo', 'ada']) {
      server = await FakeLibreChatChat.start();
      addTearDown(server.close);
      server.fake.addUser(email: '$user@example.com', password: 'pw-$user');
      await libreChat.signIn(
        LibreChatSignIn(
          url: server.url,
          email: '$user@example.com',
          password: 'pw-$user',
        ),
      );
    }
    account = (await accounts.list()).activeLibreChatAccountId!;
    await readSettled(app, libreChatModelCatalogProvider.future);
    final sending = turns.send(
      const SendTurn(model: FakeLibreChatChat.model, text: 'Is the kettle on?'),
    );
    await server.streamOpened;
    server
      ..created('question', 'Is the kettle on?')
      ..text('answer', 'It is ');
    final chat = (await sending).chatId;
    server.fake.addConversation(chat);
    app
        .read(libreChatUploadedFilesProvider.notifier)
        .record({'file_id': 'up-1', 'filename': 'kettle.txt'});
    turns.queueAdd(
      QueueAdd(chatId: chat, text: 'And the lid?', fileIds: ['up-1']),
    );

    final left = await accounts.switchTo(
      AccountRef(accountId: ada, force: true, askedOver: account),
    );
    check(left.outcome).equals(AccountChangeOutcome.done);
    await inCharge(ada);
    await accounts.switchTo(AccountRef(accountId: account));
    await until(
      app,
      chatDatabaseRepositoryProvider,
      (chats) => chats.libreChatLocation != null,
    );
    final draft = await drafts.get(DraftRef(chatId: chat));
    check(draft.text).equals('And the lid?');
    check(draft.items!.single.file!)
      ..has((file) => file.name, 'name').equals('kettle.txt')
      ..has((file) => file.destination, 'destination').equals('libreChat')
      ..has((file) => file.account, 'account').equals(account);
  });

  for (final then in ['is left', 'is signed in to anew', 'stays']) {
    test('of LibreChat, whose session ended as a message waits, $then: that is '
        'in its chat once', () async {
      final app = runtime.container;
      final libreChat = LibreChatService(
        app,
        events: events,
        accounts: accounts,
      );
      final server = await FakeLibreChatChat.start();
      addTearDown(server.close);
      server.fake.addUser(email: 'bo@example.com', password: 'pw-bo');
      final signIn = LibreChatSignIn(
        url: server.url,
        email: 'bo@example.com',
        password: 'pw-bo',
      );
      await libreChat.signIn(signIn);
      final account = (await accounts.list()).activeLibreChatAccountId!;
      await readSettled(app, libreChatModelCatalogProvider.future);
      final sending = turns.send(
        const SendTurn(model: FakeLibreChatChat.model, text: 'Is it on?'),
      );
      await server.streamOpened;
      server
        ..created('question', 'Is it on?')
        ..text('answer', 'It is ');
      final chat = (await sending).chatId;
      server.fake.addConversation(chat);
      await turns.queueAddStored(QueueAdd(chatId: chat, text: 'And the lid?'));

      server.fake
        ..expireAccessTokens()
        ..endSessions();
      app.read(libreChatApiServiceProvider)!.currentUser().ignore();
      await until(
        app,
        libreChatAuthNavigationStateProvider,
        (state) => state == AuthNavigationState.needsLogin,
      );
      await check(drafts.get(DraftRef(chatId: chat))).throws<RpcError>();

      final storage = app
          .read(libreChatDatabaseManagerProvider)
          .openForServerId(account);
      List<String> queued() => [
        for (final draft in turns.queueGet(chat).drafts) draft.text,
      ];
      Future<void> signsInAgain() async {
        await libreChat.signIn(signIn);
        check((await accounts.list()).activeLibreChatAccountId).equals(account);
        await until(app, libreChatDatabaseProvider, (open) => open != null);
      }

      switch (then) {
        case 'is left':
          final left = await accounts.switchTo(
            AccountRef(accountId: ada, force: true, askedOver: account),
          );
          check(left.outcome).equals(AccountChangeOutcome.done);
          await inCharge(ada);
          await signsInAgain();
          check((await drafts.get(DraftRef(chatId: chat))).text)
              .equals('And the lid?');
          check(queued()).isEmpty();
        case 'stays':
          await waiting.during(waiting.keep);
          // On the disk beside the draft, for as long as it waits.
          final kept = await storage.select(storage.composerDrafts).get();
          check([
            for (final row in kept)
              if (row.content.contains('And the lid?')) row.scope,
          ]).single.startsWith('chat:sent:');
          check(queued()).deepEquals(['And the lid?']);
        default:
          await signsInAgain();
          check((await drafts.get(DraftRef(chatId: chat))).text).isEmpty();
          check(queued()).deepEquals(['And the lid?']);
      }
    });
  }

  test("in a window's chat, too", () async {
    await turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Is the kettle on?',
      ),
    );
    // The send can return first, while another drain of the outbox runs.
    await owui.chats.taskStarted.future;
    final settled = Completer<void>();
    events.attach('window', (event) {
      if (event.event != ConduitEvents.queueChanged || settled.isCompleted) {
        return;
      }
      final queue = QueueState.fromJson(event.payload);
      if (queue.admissionFailed || queue.drafts.isEmpty) settled.complete();
    });
    turns.queueAdd(const QueueAdd(chatId: chatId, text: 'And the lid?'));
    subscribeWindow(events, turns, 'window', [chatId]);

    await turns.stopAnswersAnAccountChangeEnds();
    await settled.future;
    check(asked()).deepEquals(['Is the kettle on?']);
    check(turns.queueGet(chatId).drafts.single.text).equals('And the lid?');
  });

  test("in a window's chat, one on its way as the account is left is taken "
      'back', () async {
    final answer = owui.chats.holdStream!;
    await turns.send(
      const SendTurn(
        chatId: chatId,
        model: 'kettle-model',
        text: 'Is the kettle on?',
      ),
    );
    // The send can return first, while another drain of the outbox runs.
    await owui.chats.taskStarted.future;
    final kept = Completer<void>();
    events.attach('window', (event) {
      if (event.event != ConduitEvents.queueChanged || kept.isCompleted) return;
      final queue = QueueState.fromJson(event.payload);
      if (queue.admissionFailed || queue.drafts.isEmpty) kept.complete();
    });
    turns.queueAdd(const QueueAdd(chatId: chatId, text: 'And the lid?'));
    subscribeWindow(events, turns, 'window', [chatId]);
    // Its answer ends, and the batch waits for the account's settings.
    final settings = owui.holdSettings = Completer<void>();
    owui.settingsAsked = Completer<void>();
    answer.complete();
    await owui.settingsAsked.future;

    final stopped = turns.stopAnswersAnAccountChangeEnds();
    owui.holdSettings = null;
    settings.complete();
    await kept.future;
    await stopped;
    check(asked()).deepEquals(['Is the kettle on?']);
    check(turns.queueGet(chatId).drafts.single.text).equals('And the lid?');
  });
}

/// Once [ok] holds for what [provider] says.
Future<void> until<T>(
  ProviderContainer container,
  ProviderListenable<T> provider,
  bool Function(T value) ok,
) async {
  final done = Completer<void>();
  final watch = container.listen(provider, (_, value) {
    if (ok(value) && !done.isCompleted) done.complete();
  }, fireImmediately: true);
  await done.future;
  watch.close();
}
