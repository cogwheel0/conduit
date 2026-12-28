part of 'temporary_chat_hermes_test.dart';

/// A temporary chat goes on in the Hermes session it began, for as long as it is
/// open on the same connection.
void _sessionCases({
  required Future<ProviderContainer> Function(HermesApiService service) opened,
  required void Function(ProviderContainer container, Model model) pick,
  required Future<EarlierMessages> Function(Future<void> turn) askedBy,
  required Model heron,
  required Model Function() reef,
}) {
  /// [text] sent, with a yes where one is asked for.
  Future<void> say(ProviderContainer container, String text) async =>
      durableSend(
        container,
        text,
        null,
        agreed: switch (earlierMessagesNotSent(container)) {
          final earlier? => EarlierMessagesYes(earlier),
          null => null,
        },
      );

  Future<void> edit(ProviderContainer container, String was, String now) =>
      resendEditedUserMessage(
        container,
        messageId: container
            .read(chatMessagesProvider)
            .firstWhere((message) => message.content == was)
            .id,
        newText: now,
      );

  final services = <String, _Sessions Function()>{
    'Hermes Desktop': _Desktop.new,
    'the Hermes API': _Api.new,
  };

  for (final MapEntry(key: name, value: start) in services.entries) {
    for (final device in [true, false]) {
      test('a chat begun ${device ? 'on a connection' : 'with a model'} of '
          '${device ? 'this device' : 'the account'} goes on in one session on '
          '$name, whoever is asked in between', () async {
        final service = start();
        final container = await opened(service);
        if (device) {
          container
              .read(activeConversationProvider.notifier)
              .set(
                asToldTo(container.read(activeConversationProvider)!, _reef),
              );
        }
        pick(container, heron);
        await say(container, 'Low tide?');
        await say(container, 'And neap?');
        pick(container, reef());
        await say(container, 'Any herons?');
        pick(container, heron);
        await say(container, 'And spring?');
        check(service.wentTo)
            .deepEquals(['session-1', 'session-1', 'session-1']);
        check(service.asked('session-1'))
            .deepEquals(['Low tide?', 'And neap?', 'And spring?']);
      });
    }

    test('another temporary chat, another profile, and a sign-out each begin '
        'a session of their own on $name', () async {
      final service = start();
      final container = await opened(service);
      final open = container.read(activeConversationProvider.notifier);
      final chat = asToldTo(container.read(activeConversationProvider)!, _reef);
      open.set(chat);
      pick(container, heron);
      await say(container, 'Low tide?');

      final config = container.read(hermesConfigProvider.notifier) as _Config
        ..use('dusk');
      service.inUse = config.state;
      await say(container, 'In that profile?');
      config.use(null);
      service.inUse = config.state;
      check(service.wentTo).deepEquals(['session-1', 'session-2']);

      await say(container, 'Back in the first?');
      await say(container, 'And still?');
      check(service.wentTo.skip(2)).deepEquals(['session-3', 'session-3']);
      container.invalidate(openWebUiAuthSessionEpochProvider);
      await say(container, 'Signed out?');
      check(service.wentTo.last).equals('session-4');

      open.set(chat.copyWith(id: 'local:kiln'));
      await say(container, 'Somewhere else?');
      check(service.wentTo.last).equals('session-5');
    });

    test('a session that is gone on $name is begun anew', () async {
      final service = start();
      final container = await opened(service);
      pick(container, heron);
      await say(container, 'Low tide?');
      service.kept.remove('session-1');
      await say(container, 'And neap?');
      await say(container, 'And spring?');
      check(service.wentTo).deepEquals(['session-1', 'session-2', 'session-2']);
      check(container.read(chatMessagesProvider).last.error).isNull();
    });
  }

  test('an edit cuts the session of Hermes Desktop back to what the chat still '
      'shows', () async {
    final service = _Desktop();
    final container = await opened(service);
    pick(container, heron);
    for (final text in ['Low tide?', 'And neap?', 'And spring?']) {
      await say(container, text);
    }
    await edit(container, 'And neap?', 'And ebb?');
    check(service.asked('session-1')).deepEquals(['Low tide?', 'And ebb?']);
    await say(container, 'And flood?');
    check(service.wentTo.toSet()).deepEquals({'session-1'});

    // Nothing Hermes was told is left.
    await edit(container, 'Low tide?', 'High tide?');
    check(service.wentTo.last).equals('session-2');
    check(service.asked('session-2')).deepEquals(['High tide?']);
  });

  for (final how in ['is refused', 'is stopped', 'gets no answer']) {
    test('an edit whose cut $how leaves the session of Hermes Desktop to what '
        'the chat showed before', () async {
      final service = _Desktop();
      final container = await opened(service);
      pick(container, heron);
      for (final text in ['Low tide?', 'And neap?', 'And spring?']) {
        await say(container, text);
      }
      final held = Completer<void>();
      service
        ..takesPrompts = false
        ..losesCuts = how == 'gets no answer'
        ..hold = how == 'is stopped' ? held.future : null;
      final edited = edit(container, 'And neap?', 'And ebb?');
      if (how == 'is stopped') {
        while (service.models.length < 4) {
          await pumpEventQueue();
        }
        container.read(stopGenerationProvider)();
        held.complete();
      }
      await edited;
      final left = service.asked('session-1');
      check(left).not((it) => it.contains('And ebb?'));
      service
        ..takesPrompts = true
        ..hold = null;

      await say(container, 'And flood?');
      await say(container, 'And slack?');
      check(service.wentTo.reversed.take(2))
          .deepEquals(['session-2', 'session-2']);
      check(service.asked('session-1')).deepEquals(left);
      check(service.asked('session-2'))
          .deepEquals(['And flood?', 'And slack?']);
    });
  }

  test('an edit begins a session anew where the one of Hermes Desktop holds '
      'more than the chat asked', () async {
    final service = _Desktop();
    final container = await opened(service);
    pick(container, heron);
    await say(container, 'Low tide?');
    await say(container, 'And neap?');
    service.take('session-1', 'From another device');
    service.wentTo.clear();
    await edit(container, 'And neap?', 'And ebb?');
    check(service.wentTo).deepEquals(['session-2']);
    check(service.asked('session-1')).length.equals(3);
  });

  test('an edit begins a session anew on the Hermes API, with what is left of '
      'the chat', () async {
    final service = _Api();
    final container = await opened(service);
    pick(container, heron);
    await say(container, 'Low tide?');
    await say(container, 'And neap?');
    await edit(container, 'And neap?', 'And ebb?');
    check(service.wentTo).deepEquals(['session-1', 'session-1', 'session-2']);
    check(service.runs.last.$1).deepEquals([
      for (final (_, words) in _begun) words,
      'Low tide?',
      'Low at six.',
    ]);
    // The answer to the question before the edit is gone with it.
    check(container.read(chatMessagesProvider)).length
        .equals(_begun.length + 4);
  });

  test(
    'a chat with the answers of another begins a session of its own',
    () async {
      final service = _Desktop();
      final container = await opened(service);
      pick(container, heron);
      await say(container, 'Low tide?');
      final open = container.read(activeConversationProvider.notifier);
      open.set(
        container
            .read(activeConversationProvider)!
            .copyWith(
              id: 'local:copy',
              messages: container.read(chatMessagesProvider),
            ),
      );
      await say(container, 'And neap?');
      check(service.wentTo).deepEquals(['session-1', 'session-2']);
    },
  );

  test(
    'a chat that goes on as one of the account\'s keeps its session',
    () async {
      final service = _Desktop();
      final container = await opened(service);
      pick(container, heron);
      await say(container, 'Low tide?');
      container
          .read(temporaryHermesSessionsProvider)
          .moved(_chatId, 'local:next');
      final open = container.read(activeConversationProvider.notifier);
      open.set(
        container
            .read(activeConversationProvider)!
            .copyWith(
              id: 'local:next',
              messages: container.read(chatMessagesProvider),
            ),
      );
      await say(container, 'And neap?');
      check(service.wentTo).deepEquals(['session-1', 'session-1']);
    },
  );

  test('of many temporary chats, those last asked in keep their session',
      () async {
    final service = _Desktop();
    final container = await opened(service);
    pick(container, heron);
    final open = container.read(activeConversationProvider.notifier);
    final chats = [
      for (var i = 0; i <= TemporaryHermesSessions.kept; i++)
        container.read(activeConversationProvider)!.copyWith(id: 'local:$i'),
    ];
    for (var chat in chats) {
      open.set(chat);
      await say(container, 'Low tide?');
      chats[chats.indexOf(chat)] = container
          .read(activeConversationProvider)!
          .copyWith(messages: container.read(chatMessagesProvider));
    }
    service.wentTo.clear();
    for (final chat in [chats.last, chats[1], chats.first]) {
      open.set(chat);
      await say(container, 'And neap?');
    }
    check(service.wentTo).deepEquals([
      'session-${chats.length}',
      'session-2',
      'session-${chats.length + 1}',
    ]);
  });

  test('a stopped turn leaves the chat in its session', () async {
    final taken = Completer<void>();
    final service = _Desktop();
    final container = await opened(service);
    pick(container, heron);
    await say(container, 'Low tide?');
    service.hold = taken.future;
    final stopped = say(container, 'And neap?');
    while (service.models.length < 2) {
      await pumpEventQueue();
    }
    container.read(stopGenerationProvider)();
    taken.complete();
    await stopped;
    service.hold = null;
    await say(container, 'And spring?');
    check(service.wentTo.toSet()).deepEquals({'session-1'});
  });
}
