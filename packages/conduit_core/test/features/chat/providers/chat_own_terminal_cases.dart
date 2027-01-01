part of 'chat_unread_settings_test.dart';

typedef _Open = Future<ProviderContainer> Function(
  List<ChatMessage> messages,
  _Server server, {
  String? terminal,
  List<Override> overrides,
});

void _ownTerminalTests(_Open open, AppDatabase Function() db) {
  // Open WebUI 0.13.4 takes none of the account's own terminals, which its
  // settings keep: a turn that names one fails.
  for (final (version, named) in [('0.13.3', _terminal), ('0.14.3', null)]) {
    for (final (name, messages, run) in [
      for (final turn in _turns.skip(3))
        (
          turn.name,
          turn.messages,
          (ProviderContainer container) => turn.run(container, const []),
        ),
      (
        'a message queued before the update',
        _waiting,
        (ProviderContainer container) => container
            .read(Provider(ChatRequestCompletionRunner.new))
            .run(
              chatId: _chatId,
              payload: const RequestCompletionPayload(
                assistantMessageId: _answerId,
                model: 'model-1',
                terminalId: _terminal,
              ).toJson(),
            ),
      ),
    ]) {
      test('on $version $name names ${named ?? 'no terminal'}, with one of the '
          'account\'s own selected', () async {
        final server = _Server([for (var i = 0; i < 3; i++) () async => _plain]);
        final container = await open(
          messages,
          server,
          terminal: _terminal,
          overrides: [
            backendConfigProvider.overrideWithBuild(
              (_, _) => BackendConfig(serverId: _server.id, version: version),
            ),
          ],
        );
        await container.read(backendConfigProvider.future);
        await Future.any([server.asked.future, run(container)]);
        await pumpEventQueue();
        check(server.completions.single['terminal_id']).equals(named);
      });
    }
  }

  for (final (version, named) in [('0.13.3', _terminal), ('0.14.3', null)]) {
    test('on $version a message that waits for its server, to one model or to '
        'two, names ${named ?? 'no terminal'} then', () async {
      for (final compared in [false, true]) {
        final container = await open(
          _finished,
          _Server([for (var i = 0; i < 4; i++) () async => _plain]),
          terminal: _terminal,
          overrides: [
            backendConfigProvider.overrideWithBuild(
              (_, _) => BackendConfig(serverId: _server.id, version: version),
            ),
          ],
        );
        await container.read(backendConfigProvider.future);
        compared
            ? await durableCompareSend(
                container,
                'And these?',
                null,
                models: const [
                  Model(id: 'model-1', name: 'Model 1'),
                  Model(id: 'model-2', name: 'Model 2'),
                ],
              )
            : await durableSend(container, 'And?', null);
        final waiting = (await db().outboxDao.pendingForChat(_chatId))
            .where((op) => op.kind == 'requestCompletion')
            .last;
        check(
          because: compared ? 'two models' : 'one',
          (jsonDecode(waiting.payload) as Map)['terminalId'],
        ).equals(named);
        // Its page looks for the answer's task for as long as it is open.
        container.read(activeConversationProvider.notifier).set(null);
        await pumpEventQueue();
      }
    });
  }
}
