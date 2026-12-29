part of 'direct_send_turn_started_test.dart';

/// What an answer stores of itself while it is written does not keep it from
/// going on, however long the chat's upload takes.
void _uploadHeldCases() {
  Future<void> goesOn(List<DirectStreamEvent> first) async {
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
    final upload = Completer<void>();
    final adapter = _WaitingAdapter();
    final container = _directContainer(
      adapter,
      account: (api: api, store: store, permissions: Future.value({})),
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
}
