@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show durableSend;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart'
    show contextAttachmentsProvider;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady, ChatBackendNotReadyException;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show
        activeChatDraftQueueProvider,
        chatDraftQueueProvider,
        chatDraftQueueSendProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeChatIdsProvider,
        activeConversationProvider,
        loadConversationProvider,
        modelsProvider,
        openWebUiAuthSessionEpochProvider,
        selectedModelProvider;
import 'package:conduit_core/services/local_document_extraction_service.dart';
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// The queue of the chat the phone app has open, as its native page reads
/// and changes it over the protocol: the app's own queue and composer tray,
/// what the message box may offer while the answer runs, and Undo.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late EventBus events;
  late TurnsService turns;
  late FakeOwuiAuthServer owui;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;
  late DateTime now;
  Object? refuseQueue;

  setUp(() async {
    refuseQueue = null;
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    now = DateTime.utc(2026, 12, 11, 9);
    temporary = Directory.systemTemp.createTempSync('queue-open-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [
        chatDraftQueueSendProvider.overrideWithValue(
          (
            ref,
            text,
            fileIds, {
            required attachmentStates,
            toolIds,
            contextAttachments,
            onAssistantPlaceholderCreated,
            onCommitted,
            agreed,
            askedBy,
            kept,
          }) async {
            if (refuseQueue case final refusal?) throw refusal;
            await durableSend(
              ref,
              text,
              fileIds,
              attachmentStates: attachmentStates,
              toolIds: toolIds,
              contextAttachments: contextAttachments,
              onAssistantPlaceholderCreated: onAssistantPlaceholderCreated,
              onCommitted: onCommitted,
              sent: kept,
            );
          },
        ),
      ],
    );
    addTearDown(runtime.dispose);
    // The app watches which chats are answering while it runs: kept so an
    // answer's end, which marks its chat twice, finds it still there.
    final answeringChats = runtime.container.listen<Set<String>>(
      activeChatIdsProvider,
      (_, _) {},
    );
    addTearDown(answeringChats.close);
    events = EventBus();
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        final (test, done) = waiter;
        if (!test(envelope)) return false;
        done.complete(envelope);
        return true;
      });
    });
    turns = TurnsService(
      runtime.container,
      events,
      followsAppChat: true,
      now: () => now,
      // The waits before a turn pass at once.
      pause: (duration) async => now = now.add(duration),
    );
    addTearDown(turns.dispose);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model'];
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future;
  }

  /// A stored chat the app opens and a window shows, with the app's
  /// composer on its model.
  Future<String> chatOpenInApp() async {
    const chatId = 'chat-kiln';
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Kiln schedule');
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    final models = await readSettled(runtime.container, modelsProvider.future);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((m) => m.id == 'harbor-model'));
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          await readSettled(
            runtime.container,
            loadConversationProvider(chatId).future,
          ),
        );
    subscribeWindow(events, turns, 'window', <String>[chatId]);
    return chatId;
  }

  /// The app's answers in [chatId] have ended, and the pull their end asks
  /// for is done.
  Future<void> appIdle(String chatId) async {
    final idle = Completer<void>();
    final watch = runtime.container.listen<Set<String>>(activeChatIdsProvider, (
      _,
      next,
    ) {
      if (!next.contains(chatId) && !idle.isCompleted) idle.complete();
    }, fireImmediately: true);
    await idle.future;
    watch.close();
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  /// An answer of the app's own running in [chatId], held until the test
  /// ends it (or tears down).
  Future<Completer<void>> answering(String chatId) async {
    final stream = owui.chats.holdStream = Completer<void>();
    // Ended before the core goes, so nothing of it outlives the test.
    addTearDown(() async {
      if (stream.isCompleted) return;
      stream.complete();
      await appIdle(chatId);
    });
    // Marked answering once its stream is under way, so [appIdle] can tell
    // when it has ended.
    final active = Completer<void>();
    final watch = runtime.container.listen<Set<String>>(activeChatIdsProvider, (
      _,
      next,
    ) {
      if (next.contains(chatId) && !active.isCompleted) active.complete();
    }, fireImmediately: true);
    unawaited(durableSend(runtime.container, 'How hot for bisque?', null));
    await hears((e) => e.event == ConduitEvents.turnStarted);
    await active.future;
    watch.close();
    return stream;
  }

  /// Takes every draft back out, so nothing is sent when the answer ends.
  void emptyQueue(String chatId) {
    for (final draft in turns.queueGet(chatId).drafts) {
      turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: draft.id));
    }
  }

  /// A file in the app composer's tray, its upload still running.
  FileUploadState uploading(String name) {
    final file = File('${temporary.path}/$name')..writeAsStringSync(name);
    runtime.container.read(attachedFilesProvider.notifier).addFiles([
      LocalAttachment(file: file, displayName: name),
    ]);
    return runtime.container.read(attachedFilesProvider).last;
  }

  void refused(Object? Function() call, String code, [String? reason]) {
    check(call).throws<RpcError>()
      ..has((e) => e.code, 'code').equals(code)
      ..has((e) => e.args['reason'], 'reason').equals(reason);
  }

  // Nothing is followed in a chat only read, so its stored answer says. The
  // Conduit that asked for a reply saves it as running with the chat.
  const running = {'isStreaming': true, 'done': false};
  for (final (whose, author, mark, stop) in [
    ("another person's reply", 'user-ben', running, false),
    ('a reply a crash left running', 'user-ada', running, true),
    ('a finished reply', 'user-ben', {'isStreaming': true, 'done': true}, null),
  ]) {
    test('queue.get of a chat only read says of $whose whether it is to '
        'stop', () async {
      const chatId = 'chat-pantry';
      owui.chats.seed(chatId, userId: 'user-ada');
      final chat = owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>;
      chat['history'] = <String, dynamic>{
        'currentId': 'jam-a',
        'messages': <String, dynamic>{
          'jam-q': <String, dynamic>{
            'id': 'jam-q',
            'parentId': null,
            'childrenIds': <String>['jam-a'],
            'role': 'user',
            'content': 'Is the jam set?',
            'user_id': author,
            'timestamp': 1764000000,
          },
          'jam-a': <String, dynamic>{
            'id': 'jam-a',
            'parentId': 'jam-q',
            'childrenIds': <String>[],
            'role': 'assistant',
            'content': 'Nearly',
            'model': 'harbor-model',
            'user_id': author,
            'timestamp': 1764000001,
            ...mark,
          },
        },
      };
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      expect(turns.hasScope(chatId), isFalse);

      final state = await turns.queueRead(chatId);
      expect((state.answering, state.stop), (stop != null, stop ?? false));
      expect(state.offer, isFalse);

      // Another sign-in takes charge while the stored chat is read.
      final reading = turns.queueRead(chatId);
      runtime.container.invalidate(openWebUiAuthSessionEpochProvider);
      await expectLater(
        reading,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    });
  }

  test('while the app answers, the queue says so, Stop is this account\'s, '
      'and the window is told when that ends', () async {
    final chatId = await chatOpenInApp();
    final stream = await answering(chatId);

    final running = turns.queueGet(chatId);
    check(running)
      ..has((q) => q.answering, 'answering').isTrue()
      ..has((q) => q.stop, 'stop').isTrue()
      ..has((q) => q.offer, 'offer').isTrue()
      ..has((q) => q.hermes, 'hermes').equals(QueueHermes.none);
    await hears(
      (e) =>
          e.event == ConduitEvents.queueChanged &&
          QueueState.fromJson(e.payload).answering,
    );

    stream.complete();
    await appIdle(chatId);
    await hears(
      (e) =>
          e.event == ConduitEvents.queueChanged &&
          !QueueState.fromJson(e.payload).answering &&
          heard.any(
            (before) =>
                before.event == ConduitEvents.queueChanged &&
                QueueState.fromJson(before.payload).answering,
          ),
    );
    check(turns.queueGet(chatId).answering).isFalse();
  });

  /// The words in the message box of [chatId] as the next run reads them, which
  /// knows of nothing on its way.
  Future<String> draftNextTime(String chatId) async =>
      await ComposerDraftStore(
        runtime.container.read(appDatabaseProvider)!,
      ).read('chat', chatId) ??
      '';

  test('what waited in the app\'s open chat and was sent is not in its draft '
      'after the next start', () async {
    final chatId = await chatOpenInApp();
    final stream = await answering(chatId);
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'And the glaze?'));
    final queues = runtime.container.read(chatDraftQueueProvider.notifier);
    final kept = await queues.keptOf(
      runtime.container.read(activeChatDraftQueueProvider)!,
    );
    check(kept).length.equals(1);

    final before = heard.length;
    stream.complete();
    await hears(
      (e) =>
          heard.indexOf(e) >= before &&
          e.event == ConduitEvents.queueChanged &&
          QueueState.fromJson(e.payload).drafts.isEmpty,
    );
    await appIdle(chatId);
    check(
      await draftNextTime(chatId),
    ).not((it) => it.contains('And the glaze?'));
  });

  test('what waits in a chat that only a page shows is not kept, which is said, '
      'and in no draft once it was sent', () async {
    await chatOpenInApp();
    const chatId = 'chat-glaze';
    final app = runtime.container;
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze');
    await app.read(syncEngineProvider.notifier).pullChatNow(chatId);
    subscribeWindow(events, turns, 'window', <String>[chatId]);
    final stream = owui.chats.holdStream = Completer<void>();
    addTearDown(() {
      if (!stream.isCompleted) stream.complete();
    });
    final first = await turns.send(
      const SendTurn(
        chatId: chatId,
        text: 'How hot for bisque?',
        model: 'harbor-model',
      ),
    );
    check(
      turns.queueAdd(const QueueAdd(chatId: chatId, text: 'And the glaze?')),
    ).has((queue) => queue.firstInSession, 'said once').isTrue();

    owui.chats.holdStream = null;
    stream.complete();
    await hears(
      (e) =>
          e.event == ConduitEvents.turnFinished &&
          e.payload['messageId'] != first.assistantMessageId,
    );
    await turns.settled(chatId);
    check(
      await draftNextTime(chatId),
    ).not((it) => it.contains('And the glaze?'));
  });

  test('the page queues what the app composer\'s tray holds as it showed it, '
      'a file still uploading included, and the tray empties', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);
    final kiln = uploading('kiln-log.txt');

    final queue = turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: 'And the glaze firing?',
        openChat: true,
        shownTray: <String>[composerTrayFileKey(kiln)],
      ),
    );

    final draft = queue.drafts.single;
    check(draft.text).equals('And the glaze firing?');
    check(draft.attachments.single)
      ..has((a) => a.name, 'name').equals('kiln-log.txt')
      ..has((a) => a.status, 'status').equals(QueuedAttachmentStatus.uploading);
    check(draft.readiness).equals(QueueDraftReadiness.uploading);
    check(runtime.container.read(attachedFilesProvider)).isEmpty();
    emptyQueue(chatId);
  });

  test('the page\'s queue is refused, the tray untouched, when the tray holds '
      'what it did not show, or lacks what it showed', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);
    final kiln = uploading('kiln-log.txt');
    uploading('cone-chart.txt');

    refused(
      () => turns.queueAdd(
        QueueAdd(
          chatId: chatId,
          text: 'And the glaze firing?',
          openChat: true,
          shownTray: <String>[composerTrayFileKey(kiln)],
        ),
      ),
      ConduitErrorCodes.conflict,
      'trayChanged',
    );
    refused(
      () => turns.queueAdd(
        QueueAdd(
          chatId: chatId,
          text: 'And the glaze firing?',
          openChat: true,
          shownTray: <String>[
            composerTrayFileKey(kiln),
            'file:${temporary.path}/gone.txt',
          ],
        ),
      ),
      ConduitErrorCodes.conflict,
      'trayChanged',
    );
    check(runtime.container.read(attachedFilesProvider).map((f) => f.fileName))
        .deepEquals(<String>['kiln-log.txt', 'cone-chart.txt']);
    check(turns.queueGet(chatId).drafts).isEmpty();
  });

  test('a queue that names no tray leaves the app composer\'s files alone, '
      'refused while it holds any', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);
    uploading('kiln-log.txt');
    runtime.container
        .read(contextAttachmentsProvider.notifier)
        .add(
          const ChatContextAttachment(
            id: 'note-1',
            type: ChatContextAttachmentType.note,
            displayName: 'Firing notes',
          ),
        );

    refused(
      () => turns.queueAdd(
        QueueAdd(chatId: chatId, text: 'And the glaze firing?'),
      ),
      ConduitErrorCodes.conflict,
      'composerHolds',
    );
    check(runtime.container.read(attachedFilesProvider).map((f) => f.fileName))
        .deepEquals(<String>['kiln-log.txt']);
    check(runtime.container.read(contextAttachmentsProvider)).length.equals(1);
  });

  test('a queue in the app\'s open chat takes no files of its own: refused, '
      'not queued without them', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);

    refused(
      () => turns.queueAdd(
        QueueAdd(
          chatId: chatId,
          text: 'And the glaze firing?',
          openChat: true,
          fileIds: const <String>['file-kiln-log'],
        ),
      ),
      ConduitErrorCodes.invalidParams,
    );
    check(turns.queueGet(chatId).drafts).isEmpty();
  });

  test('a batch refused for a file names the reason and what its sentence '
      'takes, beside the text', () async {
    final chatId = await chatOpenInApp();
    final stream = await answering(chatId);
    turns.queueAdd(
      QueueAdd(chatId: chatId, text: 'And the north side?', openChat: true),
    );
    refuseQueue = const LocalDocumentExtractionException(
      code: LocalDocumentExtractionError.sourceTooLarge,
      documentName: 'tides.txt',
      limit: 8 * 1024 * 1024,
    );
    stream.complete();
    final told = QueueState.fromJson(
      (await hears(
        (e) =>
            e.event == ConduitEvents.queueChanged &&
            QueueState.fromJson(e.payload).admissionFailed,
      )).payload,
    );
    check(told.refusalArgs).isNotNull().deepEquals({
      'reason': 'fileRefused',
      'refusal': 'fileTooLarge',
      'name': 'tides.txt',
      'limit': '8',
    });
    check(told.refusal).isNotNull().contains('tides.txt');

    // A chat that takes no such model has its reason; another, the text alone.
    for (final (refusal, reason) in [
      (
        const ChatBackendNotReadyException(
          ChatBackendNotReady.directChatOtherModel,
        ),
        'directChatOtherModel',
      ),
      (StateError('out of reach'), null),
    ]) {
      refuseQueue = refusal;
      heard.clear();
      turns.queueRetry(QueueRetry(id: chatId));
      final again = QueueState.fromJson(
        (await hears(
          (e) =>
              e.event == ConduitEvents.queueChanged &&
              QueueState.fromJson(e.payload).admissionFailed,
        )).payload,
      );
      check(again.refusalArgs?['reason']).equals(reason);
    }
    emptyQueue(chatId);
    await appIdle(chatId);
  });

  test('a queued message has its names as markup, and is not said to be lost', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);

    final first = turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: 'First @Kiln',
        mentions: const [
          ComposerMentionDto(start: 6, end: 11, id: 'k', label: 'Kiln'),
        ],
        openChat: true,
        shownTray: const <String>[],
      ),
    );
    final second = turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: 'Second',
        openChat: true,
        shownTray: const <String>[],
      ),
    );

    check(first.drafts.single)
      ..has((d) => d.text, 'text').equals('First <@M:k|Kiln>')
      ..has((d) => d.shownText, 'as drawn').equals('First @Kiln');
    check(first.firstInSession, because: 'the chat keeps it').isFalse();
    check(second.firstInSession).isFalse();
    emptyQueue(chatId);
  });

  test('a removed message comes back between its neighbours within five '
      'seconds, and not after', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);
    for (final text in ['Cone 6?', 'Cone 10?', 'Reduction?']) {
      turns.queueAdd(
        QueueAdd(
          chatId: chatId,
          text: text,
          openChat: true,
          shownTray: const <String>[],
        ),
      );
    }
    final middle = turns.queueGet(chatId).drafts[1];

    turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: middle.id));
    now = now.add(const Duration(seconds: 4));
    final back = turns.queueRestore(
      QueueDraftRef(chatId: chatId, draftId: middle.id),
    );
    check(back.drafts.map((d) => d.text))
        .deepEquals(<String>['Cone 6?', 'Cone 10?', 'Reduction?']);

    turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: middle.id));
    now = now.add(const Duration(seconds: 6));
    refused(
      () =>
          turns.queueRestore(QueueDraftRef(chatId: chatId, draftId: middle.id)),
      ConduitErrorCodes.conflict,
    );
    check(turns.queueGet(chatId).drafts.map((d) => d.text))
        .deepEquals(<String>['Cone 6?', 'Reduction?']);
    emptyQueue(chatId);
  });

  test('one file comes out of a queued message; a message of files alone '
      'goes with its last', () async {
    final chatId = await chatOpenInApp();
    await answering(chatId);
    final kiln = uploading('kiln-log.txt');
    final cone = uploading('cone-chart.txt');
    turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: 'Read these',
        openChat: true,
        shownTray: <String>[
          composerTrayFileKey(kiln),
          composerTrayFileKey(cone),
        ],
      ),
    );
    final draft = turns.queueGet(chatId).drafts.single;

    final after = turns.queueRemoveFile(
      QueueFileRef(
        chatId: chatId,
        draftId: draft.id,
        key: draft.attachments.first.key,
      ),
    );
    check(after.drafts.single.attachments.map((a) => a.name))
        .deepEquals(<String>['cone-chart.txt']);

    final photo = uploading('photo.txt');
    turns.queueAdd(
      QueueAdd(
        chatId: chatId,
        text: '',
        openChat: true,
        shownTray: <String>[composerTrayFileKey(photo)],
      ),
    );
    final alone = turns.queueGet(chatId).drafts.last;
    final left = turns.queueRemoveFile(
      QueueFileRef(
        chatId: chatId,
        draftId: alone.id,
        key: alone.attachments.single.key,
      ),
    );
    check(left.drafts.map((d) => d.id)).not((it) => it.contains(alone.id));
    emptyQueue(chatId);
  });
}
