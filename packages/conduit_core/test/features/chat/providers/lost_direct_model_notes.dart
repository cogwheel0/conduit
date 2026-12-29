part of 'lost_direct_model_test.dart';

void _withNotes() {
  group('with the note of its connection,', () {
    /// [profile]'s models, kept in Open WebUI.
    List<Model> kept(
      ModelsApp app,
      String profile, {
      List<String> ids = const ['shared'],
    }) => app.registry.replaceProfileModels(
      profileOf(profile),
      [for (final id in ids) DirectRemoteModel(id: id)],
      source: DirectModelSource.openWebUi,
      openWebUiUrlIndex: 0,
    );

    Conversation account(String model) =>
        withChatStorageProvenance(_chat(model), ChatStorageKind.openWebUi);

    String address(String profile) =>
        ChatConnectionNote.hashAddress(profileOf(profile).baseUrl);

    /// An account whose database already holds [note] for the chat, as after a
    /// restart.
    Future<ModelsApp> noted(
      ChatConnectionNote note, {
      List<String> connections = const [],
      String? version,
    }) async {
      final database = AppDatabase(NativeDatabase.memory());
      addTearDown(database.close);
      await database.appCacheDao.setValue(
        '${kChatConnectionKeyPrefix}saved',
        encodeChatNotes({note.modelId: note}),
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      );
      final app = await start(
        signedIn: true,
        database: database,
        overrides: [
          backendConfigProvider.overrideWith(() => _Config(version)),
          openWebUiDirectConnectionsProvider.overrideWith(
            () => _Connections([for (final id in connections) profileOf(id)]),
          ),
        ],
      );
      await app.container.read(openWebUiDirectConnectionsProvider.future);
      await app.container.read(backendConfigProvider.future);
      return app;
    }

    AppDatabase store(ModelsApp app) =>
        app.container.read(appDatabaseProvider)!;

    Future<void> put(ModelsApp app, String chatId, ChatConnectionNote note) =>
        app.container.read(chatConnectionNotesProvider.notifier).put(
          store(app),
          chatId,
          [note],
        );

    Future<Map<String, ChatNotes>> stored(ModelsApp app) async => {
      for (final row in await store(
        app,
      ).appCacheDao.entriesWithPrefix(kChatConnectionKeyPrefix))
        row.key.substring(kChatConnectionKeyPrefix.length): decodeChatNotes(
          row.value,
        ),
    };

    /// Has the store fail to read and write notes, or no more.
    Future<void> failing(ModelsApp app, bool fails) => store(app)
        .customStatement(
          fails
              ? 'ALTER TABLE app_cache RENAME TO app_cache_away'
              : 'ALTER TABLE app_cache_away RENAME TO app_cache',
        );

    ChatConnectionNote on(String profile, {String model = 'shared'}) =>
        ChatConnectionNote(
          modelId: model,
          profileId: profile,
          address: address(profile),
        );

    test('of two connections that offer the model, the one that answered is '
        'taken, whichever is listed last', () async {
      for (final reversed in [false, true]) {
        final app = await noted(on('first'), connections: ['first', 'second']);
        final both = [...kept(app, 'first'), ...kept(app, 'second')];
        app.discovery.list(reversed ? both.reversed.toList() : both);
        await pumpEventQueue();
        open(app, account('shared'));
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(both.first);
      }
    });

    test('a chat whose connection is gone is not answered by the default, by '
        'the server\'s model of that id, or by another connection', () async {
      for (final (:others, :servers) in [
        (others: <String>[], servers: const <Model>[]),
        (others: <String>[], servers: const [Model(id: 'shared', name: 'S')]),
        (others: ['second'], servers: const <Model>[]),
      ]) {
        final app = await noted(on('first'), connections: others);
        _Api.more = servers;
        app.discovery.list([for (final other in others) ...kept(app, other)]);
        await app.container.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        open(app, account('shared'));
        await pumpEventQueue();
        await refused(app);
      }
    });

    test('a stand-in of the same connection goes on answering', () async {
      final app = await noted(on('first'), connections: ['first']);
      final other = kept(app, 'first', ids: ['other']).single;
      app.discovery.list([other]);
      await pumpEventQueue();
      (app.container.read(appSettingsProvider.notifier) as _Settings).change(
        other.id,
      );
      await pumpEventQueue();
      open(app, account('shared'));
      for (var send = 0; send < 2; send++) {
        await prepareChatTurnBackend(app.container);
        check(selected(app)).identicalTo(other);
        await pumpEventQueue();
      }
    });

    test('the model shown before, of another connection with the same id, is '
        'not taken for the chat\'s', () async {
      final app = await noted(on('first'), connections: ['first', 'second']);
      final [first, second] = [...kept(app, 'first'), ...kept(app, 'second')];
      app.discovery.list([first, second]);
      await pumpEventQueue();
      pick(app, second);
      open(app, account('shared'));
      await prepareChatTurnBackend(app.container);
      check(selected(app)).identicalTo(first);
    });

    test(
      'a connection whose key was edited is found by its address, unless two '
      'have it',
      () async {
        for (final twice in [false, true]) {
          final note = ChatConnectionNote(
            modelId: 'shared',
            profileId: 'before',
            address: address('after'),
          );
          final app = await noted(
            note,
            connections: ['after', if (twice) 'after'],
          );
          final now = kept(app, 'after');
          app.discovery.list(now);
          await pumpEventQueue();
          open(app, account('shared'));
          await pumpEventQueue();
          if (twice) {
            await refused(app);
          } else {
            await prepareChatTurnBackend(app.container);
            check(selected(app)).identicalTo(now.single);
          }
        }
      },
    );

    test('a note counts only while the chat is saved with its model, and ends '
        'when the account\'s own is picked', () async {
      final app = await noted(on('first'));
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      app.discovery.list(const []);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      // Went on with another model on another device.
      open(app, account(_accountDefault.id));
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals(_accountDefault.id);

      app.container.read(activeConversationProvider.notifier).set(null);
      open(app, account('shared'));
      await pumpEventQueue();
      await refused(app);
      await put(app, 'saved', const ChatConnectionNote.account('shared'));
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals('shared');
      check(selected(app))
          .isNotNull()
          .has(isLocallyMintedDirectModel, 'Direct')
          .isFalse();
    });

    test('while its notes cannot be read, a chat another connection or the '
        'server could answer is held back, and the next send reads them '
        'again', () async {
      final app = await noted(on('first'), connections: ['first', 'second']);
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      final [first, second] = [...kept(app, 'first'), ...kept(app, 'second')];
      app.discovery.list([first, second]);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      await failing(app, true);
      open(app, account('shared'));
      await pumpEventQueue();
      await refused(app, ChatBackendNotReady.modelsUnread);
      // What says by itself whose it is needs none.
      check(
        savedModelOwner(
          app.container.read,
          withChatStorageProvenance(
            _chat(localId),
            ChatStorageKind.directLocal,
          ),
          localId,
        ),
      ).isNotNull().has((it) => it.service.isDirect, 'direct').isTrue();
      await check(
        modelSavedWithChat(
          app.container.read,
          'shared',
          chat: account('shared'),
        ),
      ).throws<Object>();

      await failing(app, false);
      await prepareChatTurnBackend(app.container);
      check(selected(app)).identicalTo(first);
    });

    test('a chat the account answered stays on it after a restart, though a '
        'connection offers a model of that id', () async {
      final app = await noted(
        const ChatConnectionNote.account('shared'),
        connections: ['first'],
      );
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      final first = kept(app, 'first').single;
      app.discovery.list([first]);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      pick(app, first);
      open(app, account('shared'));
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.name).equals('Server\'s');
      final found = await modelSavedWithChat(
        app.container.read,
        'shared',
        chat: account('shared'),
      );
      check(found?.name).equals('Server\'s');
      // One nothing was noted of goes by the list, as it always has.
      final before = await modelSavedWithChat(
        app.container.read,
        'shared',
        chat: account('shared').copyWith(id: 'before'),
      );
      check(before).identicalTo(first);
    });

    test('whoever looks for the model of a chat whose connection is gone finds '
        'none, and its last answer is not continued by another', () async {
      final app = await noted(on('first'), connections: ['second']);
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      app.discovery.list(kept(app, 'second'));
      await app.container.read(modelsProvider.notifier).refresh();
      final at = DateTime.utc(2026);
      final chat = account('shared').copyWith(
        messages: [
          ChatMessage(id: 'q', role: 'user', content: 'Any?', timestamp: at),
          ChatMessage(
            id: 'a',
            role: 'assistant',
            content: 'Two',
            timestamp: at,
            model: 'shared',
          ),
        ],
      );
      open(app, chat);
      await pumpEventQueue();
      check(await modelSavedWithChat(app.container.read, 'shared', chat: chat))
          .isNull();
      await check(continueOpenWebUiAnswer(app.container, 'a'))
          .throws<ChatBackendNotReadyException>();
    });

    test(
      'a model of a gone connection is not another\'s whose own id it is',
      () async {
        final id = DirectModelId.encode('second', 'shared');
        final app = await noted(on('first', model: id));
        final second = app.registry.replaceProfileModels(profileOf('second'), [
          DirectRemoteModel(id: 'shared'),
        ]).single;
        check(second.id).equals(id);
        app.discovery.list([second]);
        await pumpEventQueue();
        pick(app, second);
        open(app, account(id));
        await pumpEventQueue();
        await refused(app);
      },
    );

    test('a note that cannot be stored counts now, and is stored with the '
        'next one', () async {
      final app = await noted(on('first'), connections: ['first']);
      app.discovery.list(kept(app, 'first'));
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      await app.container.read(modelsProvider.notifier).refresh();
      await app.container.read(chatConnectionNotesProvider.future);
      await failing(app, true);
      const own = ChatConnectionNote.account('shared');
      await put(app, 'saved', own);
      open(app, account('shared'));
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.name).equals('Server\'s');

      await failing(app, false);
      check(await stored(app)).deepEquals({
        'saved': {'shared': on('first')},
      });
      await put(app, 'other', on('first'));
      check(await stored(app)).deepEquals({
        'saved': {'shared': own},
        'other': {'shared': on('first')},
      });
    });

    for (final (what, note, version, answered) in [
      (
        'the account answered',
        const ChatConnectionNote.account('shared'),
        '0.13.3',
        'Server\'s',
      ),
      ('its connection answered', on('first'), '0.13.3', 'first'),
      ('nobody is noted for', on('first'), '0.13.4', 'Server\'s'),
    ]) {
      test('a chat $what stays there once it is read again from its server, on '
          '$version', () async {
        final app = await noted(
          note,
          connections: ['first', 'second'],
          version: version,
        );
        _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
        final [first, second] = [...kept(app, 'first'), ...kept(app, 'second')];
        app.discovery.list(version == '0.13.4' ? const [] : [first, second]);
        await app.container.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        open(app, account('shared'));
        await pumpEventQueue();

        final fresh = (await pullChatOrFetch(app.container, 'saved'))!;
        check(chatStorageKindOf(fresh)).isNull();
        app.container.read(activeConversationProvider.notifier).set(fresh);
        // Nothing of it is shown: the chat alone says whose it is.
        app.container.read(selectedModelProvider.notifier).show(null);
        await prepareChatTurnBackend(app.container);
        final model = selected(app)!;
        check(directBindingOf(model)?.profileId ?? model.name).equals(answered);
        check(app.container.read(chatConnectionNotesProvider.exists))
            .equals(version == '0.13.3');
      });
    }

    test('a note keeps the address its connection had as the turn was asked, '
        'though its key is edited meanwhile', () async {
      final app = await noted(on('first'), connections: ['second']);
      final note = answererToNote(app.container, kept(app, 'second'));
      app.container.read(openWebUiDirectConnectionsProvider.notifier).state =
          const AsyncData(null);
      note(account('shared'), store(app));
      await pumpEventQueue();
      check((await stored(app))['saved'])
          .isNotNull()
          .deepEquals({'shared': on('second')});
    });

    test('on a server that keeps no connections the notes are neither read nor '
        'written, and their store can be out of order', () async {
      final app = await noted(on('first'), version: '0.13.4');
      _Api.more = const [Model(id: 'shared', name: 'Server\'s')];
      app.discovery.list(const []);
      await app.container.read(modelsProvider.notifier).refresh();
      await pumpEventQueue();
      final before = await stored(app);
      await failing(app, true);
      open(app, account('shared'));
      await pumpEventQueue();
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.name).equals('Server\'s');
      answererToNote(app.container, [_accountDefault])(
        account('shared'),
        store(app),
      );
      await pumpEventQueue();
      check(app.container.read(chatConnectionNotesProvider.exists)).isFalse();
      await failing(app, false);
      check(await stored(app)).deepEquals(before);
    });

    for (final version in ['0.13.3', '0.13.4']) {
      test('on $version a chat of a connection that is gone is not answered by '
          'the account\'s default', () async {
        final app = await noted(on('first'), version: version);
        app.discovery.list(const []);
        await pumpEventQueue();
        open(app, account('shared'));
        await pumpEventQueue();
        await refused(app);
      });
    }

    test('on a server that keeps no connections a gone model of the account\'s '
        'gives way to the default, but not while who answered can\'t be read, '
        'which each send tries once', () async {
      final app = await noted(
        const ChatConnectionNote.account('shared'),
        version: '0.13.4',
      );
      app.discovery.list(const []);
      await pumpEventQueue();
      await failing(app, true);
      var failed = 0;
      app.container.listen(chatConnectionNotesProvider, (_, next) {
        if (next.hasError && !next.isLoading) failed++;
      });
      open(app, account('shared'));
      await pumpEventQueue();
      for (var send = 0; send < 2; send++) {
        final before = failed;
        await refused(app, ChatBackendNotReady.modelsUnread);
        await pumpEventQueue();
        check(failed - before).equals(1);
      }
      await failing(app, false);
      await prepareChatTurnBackend(app.container);
      check(selected(app)?.id).equals(_accountDefault.id);
    });

    test('a model that answers beside the chat\'s own leaves that one\'s '
        'note', () async {
      final app = await noted(on('first'));
      await put(app, 'saved', const ChatConnectionNote.account('harbor'));
      check((await stored(app))['saved']).isNotNull().deepEquals({
        'shared': on('first'),
        'harbor': const ChatConnectionNote.account('harbor'),
      });
    });

    test('a note written as its chat was deleted goes a month later', () async {
      final app = await noted(on('first'));
      final then = DateTime.now().subtract(const Duration(days: 31));
      for (final (id, at) in [('gone', then), ('new', DateTime.now())]) {
        await store(app).appCacheDao.setValue(
          '$kChatConnectionKeyPrefix$id',
          encodeChatNotes({'shared': on('first')}),
          updatedAt: at.millisecondsSinceEpoch,
        );
      }
      await app.container.read(chatConnectionNotesProvider.future);
      check((await stored(app)).keys).unorderedEquals(['saved', 'new']);
    });

    test('notes put while they are still being read are all kept, and one goes '
        'with its chat', () async {
      final app = await noted(on('first'));
      app.container.invalidate(chatConnectionNotesProvider);
      await Future.wait([
        put(app, 'one', on('first')),
        put(app, 'two', on('second')),
      ]);
      check((await stored(app)).keys).unorderedEquals(['saved', 'one', 'two']);
      await store(app).chatsDao.hardDelete('one');
      check((await stored(app)).keys).unorderedEquals(['saved', 'two']);
    });

    test('a note that cannot be read is none', () {
      for (final value in ['', '{', '[]', '{"model":1}', 'null']) {
        check(decodeChatNotes(value)).isEmpty();
      }
    });
  });
}
