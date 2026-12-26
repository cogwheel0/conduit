part of 'openwebui_account_storage_isolation_test.dart';

/// Open WebUI, with one note gone from it, and every request it got.
final class _GoneNoteServer implements HttpClientAdapter {
  final asked = Completer<void>();
  final answer = Completer<void>();
  final requests = <({String what, Object? session, String body})>[];

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    requests.add((
      what: '${options.method} $path',
      session: options.headers['Authorization'],
      body: '${options.data}',
    ));
    if (path == '/api/v1/notes/tides') {
      if (!asked.isCompleted) asked.complete();
      await answer.future;
      return _json(
        '{"detail":"We could not find what you\'re looking for :/"}',
        404,
      );
    }
    return _json('[]');
  }

  ResponseBody _json(String body, [int status = 200]) =>
      ResponseBody.fromString(
        body,
        status,
        headers: {
          Headers.contentTypeHeader: ['application/json'],
        },
      );

  @override
  void close({bool force = false}) {}
}

void _goneNoteTests() {
  // The check for notes deleted elsewhere leaves a copy of unsent words, which
  // goes out as a new note: only ever as the account that wrote them.
  for (final (moment, copied) in [
    ('while the server is asked about it', false),
    ('once its copy waits to be sent', true),
  ]) {
    for (final (who, server) in [
      ('another person on the same account', _server),
      ('another account', _serverTwo),
    ]) {
      test('the words in a note deleted elsewhere never go out for $who who '
          'signs in $moment', () async {
        final gone = _GoneNoteServer();
        final api = ApiService(
          serverConfig: _server,
          workerManager: WorkerManager(),
          authToken: 'token-a',
        )..dio.httpClientAdapter = gone;
        addTearDown(api.dispose);
        final harness = await _harness(
          apiOverride: apiServiceProvider.overrideWith(
            (ref) => ref.watch(_apiSelectionProvider),
          ),
          additionalOverrides: [
            isOnlineProvider.overrideWithValue(true),
            legacyConversationCachePurgerProvider.overrideWith(
              (ref) => () async {},
            ),
          ],
        );
        final container = harness.container;
        final old = harness.serverA;
        container.read(_apiSelectionProvider.notifier).set(api);
        await old.notesDao.mergeServerNote(
          serverRaw: {
            'id': 'tides',
            'user_id': _userA.id,
            'title': 'Tides',
            'data': {
              'content': {'md': 'the start'},
            },
            'created_at': 1,
            'updated_at': 1,
          },
          readerId: _userA.id,
        );
        await old.notesDao.updateNoteWithOutbox(
          'tides',
          data: Value(
            jsonEncode({
              'content': {'md': 'words of A'},
            }),
          ),
          localUpdatedAtNs: 2,
          enqueue: false,
        );

        final checking = container
            .read(syncEngineProvider.notifier)
            .reconcileNow();
        await gone.asked.future;
        if (copied) {
          gone.answer.complete();
          await checking;
          final copy = (await old.select(old.notes).get()).single;
          check(copy.isConflictCopy).isTrue();
          check(copy.data).contains('words of A');
          check((await old.outboxDao.pendingForChat(copy.id)).single.kind)
              .equals('noteCreate');
        }

        // The client of the same server outlives the change.
        final isolation = container.read(
          openWebUiAccountStorageIsolationProvider.notifier,
        );
        if (server != _server) isolation.beginAccountSwitch();
        api.updateAuthToken('token-b');
        harness.serverSelection.set(server);
        harness.auth.publish(_authenticated('token-b', _userB));
        if (!copied) gone.answer.complete();
        await checking;
        for (var turn = 0; turn < 5; turn++) {
          await Future<void>.delayed(Duration.zero);
          await isolation.settled;
        }
        final opened = container.read(appDatabaseProvider);
        check(opened).isNotNull().not((it) => it.identicalTo(old));
        await container.read(syncEngineProvider.notifier).drainNow();

        check([
          for (final request in gone.requests)
            if (request.body.contains('words of A') ||
                request.what.startsWith('POST'))
              request.what,
        ]).isEmpty();
        check(await opened!.select(opened.notes).get()).isEmpty();
        check(await opened.select(opened.outboxOps).get()).isEmpty();
      });
    }
  }
}
