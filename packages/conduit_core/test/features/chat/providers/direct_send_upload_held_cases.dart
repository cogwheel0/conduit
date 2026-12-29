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

  test(
    'an answer goes on after a picture it made',
    () => goesOn(const [
      DirectGeneratedImage(
        dataUrl: 'data:image/png;base64,AQID',
        mediaType: 'image/png',
      ),
    ]),
  );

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
