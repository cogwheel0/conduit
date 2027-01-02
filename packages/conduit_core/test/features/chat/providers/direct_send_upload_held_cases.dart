part of 'direct_send_turn_started_test.dart';

/// What an answer stores of itself while it is written does not keep it from
/// going on, however long the chat's upload takes.
void _uploadHeldCases() {
  /// An account that keeps the chat.
  _Account keeps() {
    final store = AppDatabase(NativeDatabase.memory());
    addTearDown(store.close);
    final api = ApiService(
      serverConfig: const ServerConfig(
        id: 'harbour',
        name: 'Harbour',
        url: 'https://harbour.example.test',
      ),
      workerManager: WorkerManager(),
    );
    addTearDown(api.dispose);
    return (api: api, store: store, permissions: Future.value({}));
  }

  Future<void> goesOn(List<DirectStreamEvent> first) async {
    final account = keeps();
    final store = account.store;
    final upload = Completer<void>();
    final adapter = _WaitingAdapter();
    final container = _directContainer(
      adapter,
      account: account,
      upload: upload.future,
    );
    var over = false;
    final send = durableSend(
      container,
      'Draw a heron',
      null,
    ).whenComplete(() => over = true);
    await adapter.asked.future;

    // Each stored as it comes, with an upload asked for that does not end.
    first.forEach(adapter.events.add);
    adapter.events
      ..add(const DirectContentDelta('There it stands.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    final answers = store.select(store.messages)
      ..where((t) => t.role.equals('assistant'));
    await answers.watch().firstWhere(
      (rows) => rows.any((row) => row.content == 'There it stands.'),
    );

    // The run itself lasts until the chat is uploaded.
    check(over).isFalse();
    upload.complete();
    await send;
  }

  for (final stopped in [false, true]) {
    test('in a voice call new words go out though the answer '
        '${stopped ? 'they end' : 'before them'} is still uploaded', () async {
      final upload = Completer<void>();
      final adapter = _WaitingAdapter();
      final container = _directContainer(
        adapter,
        account: keeps(),
        upload: upload.future,
      );
      Future<void> say(String words) => container.read(chatVoiceSendProvider)(
        container,
        words,
        isVoiceMode: true,
      );
      await say('Any herons?');
      final first = adapter.events..add(const DirectContentDelta('Two.'));
      if (!stopped) {
        first.add(const DirectStreamDone());
        await adapter.finish();
      }
      await pumpEventQueue();
      adapter.prepareNextRun();
      var back = false;
      unawaited(say('And egrets?').whenComplete(() => back = true));
      for (var turn = 0; turn < 50 && !back; turn++) {
        await pumpEventQueue();
      }
      check(back).isTrue();
      check(adapter.runs).equals(2);
      check(container.read(chatDraftQueueProvider)).isEmpty();
      upload.complete();
    });
  }

  test(
    'an answer goes on after a picture it made',
    () => goesOn(const [
      DirectGeneratedImage(
        dataUrl: 'data:image/png;base64,AQID',
        mediaType: 'image/png',
      ),
    ]),
  );

  for (final stopped in [false, true]) {
    test('a turn ${stopped ? 'stopped' : 'refused'} before it is asked says '
        'that its answer is stored', () async {
      final account = keeps();
      final read = Completer<void>();
      account.api.dio
        ..interceptors.clear()
        ..httpClientAdapter = _HeldReads(read);
      final upload = Completer<void>();
      final adapter = _WaitingAdapter();
      final container = _directContainer(
        adapter,
        account: account,
        upload: upload.future,
        tray: [
          FileUploadState(
            file: File('/synthetic/tray/heron.png'),
            fileName: 'heron.png',
            fileSize: 3,
            progress: 1,
            status: FileUploadStatus.completed,
            fileId: 'file-heron',
            isImage: true,
          ),
        ],
      );
      final shown = Completer<ChatSendPlaceholderHandle>();
      final send = durableSend(container, 'Which bird?', [
        'file-heron',
      ], onAssistantPlaceholderCreated: shown.complete);
      final handle = await shown.future;
      await read.future;
      if (stopped) {
        container.read(stopGenerationProvider)();
      } else {
        (account.api.dio.httpClientAdapter as _HeldReads).refuse();
      }
      await handle.whenAnswerStored;
      final rows = await account.store.select(account.store.messages).get();
      check(rows.last.role).equals('assistant');
      check((jsonDecode(rows.last.payload) as Map)['isStreaming'])
          .equals(false);
      check(adapter.requests).isEmpty();

      upload.complete();
      await send.then((_) {}, onError: (Object _) {});
    });
  }

  for (final (onServer, open) in [(false, true), (true, true), (true, false)]) {
    test('the words of an answer are stored as the app goes to the background, '
        'in a chat the server ${onServer ? 'has' : 'is to have'}'
        '${open ? '' : ' and another one open'}', () async {
      final store = keeps();
      final adapter = _WaitingAdapter();
      final container = _directContainer(adapter, account: store);
      final locks = container.read(chatLocksProvider);
      var asked = 'Draw a heron';
      Future<void>? send = durableSend(container, asked, null);
      await adapter.asked.future;
      if (onServer) {
        adapter.events
          ..add(const DirectContentDelta('There it stands.'))
          ..add(const DirectStreamDone());
        await adapter.finish();
        await send;
        final made = container.read(activeConversationProvider)!.id;
        await locks.runExclusive(
          made,
          () => IdRemapper(store.store).remapChat(
            localId: made,
            serverId: 'srv-heron',
            serverCreatedAt: 1,
            serverUpdatedAt: 1,
          ),
        );
        final chats = container.read(activeConversationProvider.notifier);
        chats.set(
          container
              .read(activeConversationProvider)!
              .copyWith(id: 'srv-heron'),
        );
        adapter.prepareNextRun();
        send = durableSend(container, asked = 'And an egret', null);
        await adapter.asked.future;
      }
      final db = store.store;
      Future<MessageRow> last(String role) async =>
          (await (db.select(db.messages)
                    ..where((t) => t.role.equals(role))
                    ..orderBy([(t) => OrderingTerm.asc(t.orderIndex)]))
                  .get())
              .last;
      final question = await last('user');
      check(question.content).equals(asked);

      final saved = Completer<void>();
      final saving = locks.runInBackground(
        question.chatId,
        () => locks.lend(question.chatId, saved.future),
      );
      if (!open) startNewChat(container);
      adapter.events.add(const DirectContentDelta('It wades'));
      await pumpEventQueue();
      await container.read(chatMessagesProvider.notifier).persistPauseCheckpoint();

      final answer = await last('assistant');
      check(answer.content).equals('It wades');
      check(answer.parentId).equals(question.id);
      check(answer.dirty).isTrue();
      check(await last('user')).equals(question);
      check(
        await db.outboxDao.hasUnconfirmedUpdate(question.chatId) ||
            await db.outboxDao.liveCreateForChat(question.chatId) != null,
      ).isTrue();

      saved.complete();
      await saving;
      // Ended there, the app finds them as it starts again.
      final again = _directContainer(_WaitingAdapter(), account: store);
      final opened = await again.read(
        loadConversationProvider(question.chatId).future,
      );
      check(opened.messages.last.content).equals('It wades');
      check(opened.messages.last.isStreaming).isFalse();
      check((await last('assistant')).dirty).isTrue();

      adapter.events
        ..add(const DirectContentDelta(' in the reeds.'))
        ..add(const DirectStreamDone());
      await adapter.finish();
      await send;
      check((await last('assistant')).content).equals('It wades in the reeds.');
    });
  }

  for (final (what, more) in [
    ('the whole answer', const <DirectStreamEvent>[
      DirectContentDelta(' in the reeds.'),
      DirectStreamDone(),
    ]),
    ('more of it and a picture', const <DirectStreamEvent>[
      DirectContentDelta(' in the reeds.'),
      DirectGeneratedImage(
        dataUrl: 'data:image/png;base64,AQID',
        mediaType: 'image/png',
      ),
    ]),
  ]) {
    test('words that wait to be stored as the chat gets its server\'s id do not '
        'go over $what', () async {
      final account = keeps();
      final adapter = _WaitingAdapter();
      // The run is over only once the chat is uploaded.
      final upload = Completer<void>();
      final container = _directContainer(
        adapter,
        account: account,
        upload: upload.future,
      );
      final send = durableSend(container, 'Draw a heron', null);
      await adapter.asked.future;
      adapter.events.add(const DirectContentDelta('It wades'));
      await pumpEventQueue();
      final answers = account.store.select(account.store.messages)
        ..where((t) => t.role.equals('assistant'));

      final here = container.read(activeConversationProvider)!.id;
      final engine =
          container.read(syncEngineProvider.notifier) as _RemapSyncEngine;
      final waits = Completer<void>();
      final moving = container.read(chatLocksProvider).runExclusive(
        here,
        () async {
          await waits.future;
          await engine.remapper.remapChat(
            localId: here,
            serverId: 'srv-heron',
            serverCreatedAt: 1,
            serverUpdatedAt: 1,
          );
          await pumpEventQueue();
          // Under the new id, while the old one's lock is still held.
          more.forEach(adapter.events.add);
          if (more.last is DirectStreamDone) await adapter.finish();
          await answers.watchSingle().firstWhere(
            (row) => row.content == 'It wades in the reeds.',
          );
        },
      );
      final storing = container
          .read(chatMessagesProvider.notifier)
          .persistPauseCheckpoint();
      await pumpEventQueue();
      waits.complete();
      await moving;
      await storing;

      final stored = await answers.getSingle();
      check(stored.chatId).equals('srv-heron');
      check(stored.content).equals('It wades in the reeds.');
      final payload = jsonDecode(stored.payload) as Map;
      check(payload['isStreaming']).equals(more.last is! DirectStreamDone);
      check((payload['files'] as List?) ?? const [])
          .length
          .equals(more.last is DirectStreamDone ? 0 : 1);
      if (more.last is! DirectStreamDone) {
        adapter.events.add(const DirectStreamDone());
        await adapter.finish();
      }
      upload.complete();
      await send;
    });
  }

  test('a message that waits as the chat gets its server\'s id goes into the '
      'chat it is now', () async {
    final account = keeps();
    final adapter = _WaitingAdapter();
    final container = _directContainer(adapter, account: account);
    final first = durableSend(container, 'Draw a heron', null);
    await adapter.asked.future;
    adapter.events
      ..add(const DirectContentDelta('There it stands.'))
      ..add(const DirectStreamDone());
    await adapter.finish();
    await first;
    final before = container.read(activeConversationProvider)!.id;

    // The end of a creation: the chat moves, and the lock is free after.
    final moves = Completer<void>();
    final moving = container.read(chatLocksProvider).runExclusive(
      before,
      () async {
        await moves.future;
        await IdRemapper(account.store).remapChat(
          localId: before,
          serverId: 'srv-heron',
          serverCreatedAt: 1,
          serverUpdatedAt: 1,
        );
      },
    );
    adapter.prepareNextRun();
    final second = durableSend(container, 'And an egret', null);
    await pumpEventQueue(times: 200);
    moves.complete();
    await moving;
    await adapter.asked.future;
    adapter.events.add(const DirectStreamDone());
    await adapter.finish();
    await second;

    final rows = await account.store.select(account.store.messages).get();
    check(rows).length.equals(4);
    check(rows.map((row) => row.chatId).toSet()).deepEquals({'srv-heron'});
  });
}

/// A server that says when it is first asked, and refuses once told to.
final class _HeldReads implements HttpClientAdapter {
  _HeldReads(this.asked);
  final Completer<void> asked;
  final _refused = Completer<void>();

  void refuse() => _refused.complete();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<List<int>>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (!asked.isCompleted) asked.complete();
    await Future.any([_refused.future, ?cancelFuture]);
    return ResponseBody.fromString('{}', 404);
  }

  @override
  void close({bool force = false}) {}
}
