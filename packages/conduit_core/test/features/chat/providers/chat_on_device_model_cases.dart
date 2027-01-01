part of 'lost_direct_model_test.dart';

/// The Direct connections saved on this device.
final class _Saved extends DirectConnectionProfilesController {
  _Saved(this.profiles);
  final List<DirectConnectionProfile> profiles;

  @override
  Future<List<DirectConnectionProfile>> build() async => profiles;

  void now(List<DirectConnectionProfile> profiles) =>
      state = AsyncData(profiles);
}

/// Hermes on the connection [inUse], with two saved.
final class _TwoAgents extends HermesConfigController {
  _TwoAgents(this.inUse, {this.on = true, this.signsIn = false});
  final String inUse;
  final bool on;

  /// Whether they are gateways that sign in themselves, and nobody has.
  final bool signsIn;

  @override
  HermesConfig build() => HermesConfig(
    enabled: on,
    baseUrl: 'https://$inUse.example',
    mode: signsIn
        ? HermesBackendMode.desktopGateway
        : HermesBackendMode.responsesApi,
    desktopAuthKind: signsIn
        ? HermesDesktopAuthKind.nativePkce
        : HermesDesktopAuthKind.legacyToken,
    apiKey: signsIn ? null : 'synthetic',
    connectionId: inUse,
    name: inUse,
  );

  @override
  Future<void> waitForSecretsHydration() async {}

  @override
  Future<void> setActiveConnection(
    String connectionId, {
    bool Function()? wanted,
  }) async => state = state.copyWith(
    baseUrl: 'https://$connectionId.example',
    connectionId: connectionId,
    name: connectionId,
  );

  final _names = {'pier': 'pier', 'gate': 'gate'};

  @override
  List<HermesConnectionProfile> get connections => [
    for (final MapEntry(key: id, value: name) in _names.entries)
      HermesConnectionProfile(
        id: id,
        name: name,
        baseUrl: 'https://$id.example',
        documentTrustPrincipalId: id,
      ),
  ];

  void rename(String id, String name) {
    _names[id] = name;
    ref.read(hermesConnectionsRevisionProvider.notifier).bump();
  }

  void turn({required bool on}) => state = state.copyWith(enabled: on);
}

/// The notes, read once [hold] is over.
final class _LateNotes extends ChatConnectionNotes {
  _LateNotes(this.hold);
  final Future<void> hold;

  @override
  FutureOr<Map<String, ChatNotes>> build() async {
    final read = super.build();
    await hold;
    return await read;
  }
}

void _onThisDevice() {
  group('a chat of the account on a model of this device,', () {
    late AppDatabase store;
    setUp(() {
      store = AppDatabase(NativeDatabase.memory());
      addTearDown(store.close);
    });

    /// The app as it starts, on the store the last one left.
    Future<ModelsApp> begin({
      String agent = 'pier',
      bool hermes = true,
      bool signsIn = false,
      bool apple = false,
      List<String> connections = const ['local'],
      Future<void>? notesAfter,
      String version = '0.14.3',
      List<Override> more = const [],
    }) async {
      final app = await start(
        signedIn: true,
        database: store,
        hermes: () => _TwoAgents(agent, on: hermes, signsIn: signsIn),
        overrides: [
          ...more,
          // From 0.13.4 on it keeps no connections of its own.
          backendConfigProvider.overrideWith(() => _Config(version)),
          databaseOpenerProvider.overrideWithValue(_MemoryDatabaseOpener()),
          if (notesAfter != null)
            chatConnectionNotesProvider.overrideWith(
              () => _LateNotes(notesAfter),
            ),
          applePccPlatformSupportedProvider.overrideWithValue(true),
          appleOnDeviceEnabledProvider.overrideWithBuild((_, _) => apple),
          applePccEnabledProvider.overrideWithBuild((_, _) => apple),
          directConnectionProfilesProvider.overrideWith(
            () => _Saved([for (final id in connections) profileOf(id)]),
          ),
        ],
      );
      await app.container.read(backendConfigProvider.future);
      return app;
    }

    void openIt(ModelsApp app) => open(
      app,
      withChatStorageProvenance(
        _chat(_accountDefault.id),
        ChatStorageKind.openWebUi,
      ),
    );

    /// Picks [model] in the open chat, as its picker does, and ends the app.
    Future<void> pickAndEnd(ModelsApp app, Model model) async {
      openIt(app);
      await pumpEventQueue();
      check(
        applyChatModelPick(
          app.container,
          model,
          target: captureChatSendOwner(app.container),
        ),
      ).isTrue();
      await pumpEventQueue();
      check(selected(app)?.id).equals(model.id);
      app.container.dispose();
      await pumpEventQueue();
    }

    Future<Model?> sendsWith(ModelsApp app) async {
      await prepareChatTurnBackend(app.container);
      return selected(app);
    }

    test('Direct: opens on it after a restart, once its connection is read, '
        'and not on the server\'s meanwhile', () async {
      final before = await begin();
      final local = mint(before, 'local');
      before.discovery.list([local]);
      await pickAndEnd(before, local);

      final app = await begin();
      openIt(app);
      await pumpEventQueue();
      var ready = false;
      final sending = sendsWith(app).then((model) {
        ready = true;
        return model;
      });
      await pumpEventQueue();
      check(ready).isFalse();
      final again = mint(app, 'local');
      app.discovery.list([again]);
      check(await sending).identicalTo(again);
    });

    test('Direct: opens on the one its last message went to', () async {
      await store.chatsDao.upsertEnvelopeStub(
        id: 'saved',
        title: 'Saved',
        createdAt: 1,
        updatedAt: 1,
      );
      final before = await begin();
      final local = mint(before, 'local');
      before.discovery.list([local]);
      openIt(before);
      await pumpEventQueue();
      pick(before, local);
      // Nobody answers there.
      await sendMessageWithContainer(before.container, 'Any birds?', null)
          .catchError((Object _) {});
      before.container.dispose();

      final app = await begin();
      final again = mint(app, 'local');
      app.discovery.list([again]);
      openIt(app);
      check(await sendsWith(app)).identicalTo(again);
    });

    for (final id in [kAppleOnDeviceProfileId, kApplePccProfileId]) {
      test('$id: opens on it after a restart, and is not moved to the '
          'server\'s while the device does not offer it', () async {
        Model apple(ModelsApp app) => app.registry.replaceProfileModels(
          id == kApplePccProfileId
              ? DirectConnectionProfile.applePrivateCloudCompute()
              : DirectConnectionProfile.appleOnDevice(),
          [DirectRemoteModel(id: 'system')],
        ).single;
        final before = await begin(apple: true);
        final model = apple(before);
        before.discovery.list([model]);
        await pickAndEnd(before, model);

        final app = await begin(apple: true);
        final again = apple(app);
        app.discovery.list(const []);
        openIt(app);
        await pumpEventQueue();
        await refused(app);
        app.discovery.list([again]);
        check(await sendsWith(app)).identicalTo(again);

        // Turned off.
        final off = await begin();
        off.discovery.list(const []);
        openIt(off);
        check((await sendsWith(off))?.id).equals(_accountDefault.id);
      });
    }

    for (final (left, pickedByHand) in [
      ('direct', false),
      ('direct', true),
      ('server', false),
      ('server', true),
    ]) {
      test('$left: keeps its model${pickedByHand ? ', picked by hand,' : ''} '
          'when a Hermes chat is opened from it, and so does that one', () async {
        final app = await begin();
        final container = app.container;
        final local = mint(app, 'local');
        app.discovery.list([local]);
        final own = left == 'direct' ? local : _accountDefault;
        Conversation tide() => withChatStorageProvenance(
          _chat(own.id, id: 'tide').copyWith(
            metadata: {
              if (left == 'direct') kSavedOnDirectConnectionMetadataKey: own.id,
            },
          ),
          ChatStorageKind.openWebUi,
        );
        Future<Model?> asked() => Future.value(
          TurnModel.chosenNow(
            container,
            container.read(activeConversationProvider),
          ).find(
            container,
            askedAs: captureChatMutationOwner(
              container,
              container.read(activeConversationProvider),
            ),
          ),
        );
        open(app, tide());
        await pumpEventQueue();
        if (pickedByHand) pick(app, own);

        final agent = hermesSyntheticModel(name: 'pier');
        Conversation pier() => markNativeHermesConversation(
          _chat(agent.id, id: 'local:hermes_pier'),
        );
        for (var visit = 0; visit < 2; visit++) {
          openHermesChat(container.read, pier(), agent);
          await pumpEventQueue();
          // No default takes its place.
          await restoreDefaultModel(container);
          check(selected(app)?.id).equals(agent.id);
          check((await asked())?.id).equals(agent.id);

          open(app, tide());
          await pumpEventQueue();
          check(selected(app)?.id).equals(own.id);
          check((await asked())?.id).equals(own.id);
        }
      });
    }

    test('Hermes: opens on it after a restart', () async {
      final before = await begin();
      before.discovery.list(const []);
      await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));

      final app = await begin();
      app.discovery.list(const []);
      openIt(app);
      final model = await sendsWith(app);
      check(model).isNotNull().has(isHermesModel, 'Hermes').isTrue();
      check(model!.name).equals('pier');
    });

    for (final onDevice in [true, false]) {
      test('its page names no other model until it is known that it is on '
          '${onDevice ? 'Hermes' : 'its server\'s'}, and a message waits for '
          'that', () async {
        final before = await begin();
        before.discovery.list(const []);
        if (onDevice) {
          await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));
        }

        final read = Completer<void>();
        final app = await begin(notesAfter: read.future);
        app.discovery.list(const []);
        await app.container.read(modelsProvider.notifier).refresh();
        await pumpEventQueue();
        check(selected(app)?.id).equals(_accountDefault.id);
        final named = <String?>[];
        app.container.listen(openChatModelShownProvider, (_, shown) {
          if (!shown.pending) named.add(shown.own ?? selected(app)?.name);
        });
        check(app.container.read(openChatModelShownProvider).pending).isFalse();
        openIt(app);
        await pumpEventQueue();
        check(app.container.read(openChatModelShownProvider).pending).isTrue();
        var ready = false;
        final sending = sendsWith(app).then((model) {
          ready = true;
          return model;
        });
        await pumpEventQueue();
        check(ready).isFalse();

        read.complete();
        final name = onDevice ? 'pier' : _accountDefault.name;
        check((await sending)?.name).equals(name);
        await pumpEventQueue();
        check(app.container.read(openChatModelShownProvider).pending).isFalse();
        check(named.toSet()).deepEquals({name});
      });
    }

    for (final answered in [true, false]) {
      test('offline, one on a model that no list here holds goes by '
          '${answered ? 'the name its answers have' : 'its id'}, and by the '
          'server\'s once that is back', () async {
        final online = StateProvider((_) => false);
        final app = await start(
          signedIn: true,
          database: store,
          overrides: [
            backendConfigProvider.overrideWith(() => _Config('0.14.3')),
            isOnlineProvider.overrideWith((ref) => ref.watch(online)),
          ],
        );
        app.discovery.list(const []);
        _Api.away = true;
        addTearDown(() => _Api.away = false);
        await pumpEventQueue();
        open(
          app,
          withChatStorageProvenance(
            _chat('tide-mini').copyWith(
              messages: [
                if (answered)
                  ChatMessage(
                    id: 'answer',
                    role: 'assistant',
                    content: 'High water is at nine.',
                    timestamp: DateTime.utc(2026),
                    model: 'tide-mini',
                    metadata: const {'modelName': 'The tide table'},
                  ),
              ],
            ),
            ChatStorageKind.openWebUi,
          ),
        );
        app.container.listen(openChatModelShownProvider, (_, _) {});
        await pumpEventQueue();
        check(app.container.read(openChatModelShownProvider)).equals((
          pending: false,
          own: answered
              ? 'The tide table'
              : displayNameForModel(
                  const Model(id: 'tide-mini', name: 'tide-mini'),
                ),
        ));

        _Api.away = false;
        hide(const [Model(id: 'tide-mini', name: 'Tides')]);
        app.container.read(online.notifier).state = true;
        await app.container.read(modelsProvider.notifier).refresh();
        await sendsWith(app);
        await pumpEventQueue();
        check(selected(app)?.name).equals('Tides');
        check(app.container.read(openChatModelShownProvider)).equals((
          pending: false,
          own: null,
        ));
      });
    }

    test('the open chat read again with another model is named by that one', () async {
      final app = await start(
        signedIn: true,
        database: store,
        more: const [Model(id: 'tide', name: 'Tides')],
      );
      app.discovery.list(const []);
      await app.container.read(modelsProvider.notifier).refresh();
      openIt(app);
      await sendsWith(app);
      app.container.listen(openChatModelShownProvider, (_, _) {});
      await pumpEventQueue();
      check(app.container.read(openChatModelShownProvider)).equals((
        pending: false,
        own: null,
      ));
      open(
        app,
        app.container.read(activeConversationProvider)!.copyWith(model: 'tide'),
      );
      await pumpEventQueue();
      final shown = app.container.read(openChatModelShownProvider);
      check(shown.pending).isFalse();
      check(shown.own ?? selected(app)?.name).equals('Tides');
      check((await sendsWith(app))?.id).equals('tide');
    });

    test('no model is named while another chat is opened, and the one picked '
        'for a new chat stays', () async {
      final app = await begin();
      app.discovery.list(const []);
      await pumpEventQueue();
      bool pending() =>
          app.container.read(openChatModelShownProvider).pending;
      check(pending()).isFalse();
      final loading = app.container.read(
        isLoadingConversationProvider.notifier,
      );
      loading.set(true);
      check(pending()).isTrue();
      loading.set(false);
      check(pending()).isFalse();
    });

    test('what was noted of it is read as it is loaded', () async {
      await store.chatsDao.upsertLocalOnlyChat(
        rows: ChatBlobMapper.blobToRows(
          blob: const {'title': 'Saved'},
          chatId: 'saved',
          title: 'Saved',
          createdAt: 1,
          updatedAt: 1,
        ),
      );
      final app = await begin();
      app.discovery.list(const []);
      await loadConversationOnce(app.container, 'saved');
      check(app.container.read(chatConnectionNotesProvider).hasValue).isTrue();
    });

    test('Hermes: opening it while another connection is in use switches '
        'nothing', () async {
      final before = await begin();
      before.discovery.list(const []);
      await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));

      final app = await begin(agent: 'gate');
      app.discovery.list(const []);
      openIt(app);
      await pumpEventQueue();
      check(selected(app)).isNotNull().has(isHermesModel, 'Hermes').isTrue();
      check(app.container.read(hermesConfigProvider).connectionId)
          .equals('gate');
    });

    test('Hermes: one that only its session says is on another connection is '
        'called by the name that one has now', () async {
      final app = await begin(agent: 'gate');
      app.discovery.list(const []);
      final gate = hermesSyntheticModel(name: 'gate');
      app.container.read(selectedModelProvider.notifier).set(gate);
      final hermes =
          app.container.read(hermesConfigProvider.notifier) as _TwoAgents;
      open(
        app,
        markNativeHermesConversation(
          Conversation(
            id: 'local:hermes_tides',
            title: 'Tides',
            createdAt: DateTime.utc(2026),
            updatedAt: DateTime.utc(2026),
            model: gate.id,
            metadata: {
              'hermesSessionId': 'tides',
              kHermesConnectionIdentityMetadataKey:
                  HermesConfigController.connectionIdentityFor(
                    hermes.connections.first,
                  ),
            },
          ),
        ),
      );
      app.container.listen(openChatModelShownProvider, (_, _) {});
      await pumpEventQueue();
      check(app.container.read(openChatModelShownProvider).own).equals('pier');
      hermes.rename('pier', 'Skerry');
      check(app.container.read(openChatModelShownProvider).own)
          .equals('Skerry');
      // The one in use, picked there by hand, comes first.
      check(
        applyChatModelPick(
          app.container,
          gate,
          target: captureChatSendOwner(app.container),
        ),
      ).isTrue();
      await pumpEventQueue();
      check(app.container.read(openChatModelShownProvider).own).isNull();
      hermes.rename('gate', 'Harbour');
      app.container
          .read(selectedModelProvider.notifier)
          .set(hermesSyntheticModel(name: 'Harbour'));
      await pumpEventQueue();
      check(app.container.read(openChatModelShownProvider).own).isNull();
    });

    for (final (agreed, early) in [
      (true, false),
      (false, false),
      (true, true),
    ]) {
      test('Hermes: a message in it asks for its connection while another is in '
          'use, with no answer there yet, and goes to the one that was '
          '${agreed ? 'agreed to' : 'kept'}'
          '${early ? ', also when it is sent before the notes are read' : ''}',
          () async {
        final before = await begin();
        before.discovery.list(const []);
        await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));

        final asked = <String>[];
        final read = Completer<void>();
        if (!early) read.complete();
        final app = await begin(
          agent: 'gate',
          notesAfter: read.future,
          more: [
            hermesConnectionSwitchPromptProvider.overrideWithValue((
              name, {
              required removed,
              required withoutHistory,
              required chatId,
            }) async {
              check(removed).isFalse();
              asked.add(name);
              return agreed;
            }),
          ],
        );
        app.discovery.list(const []);
        openIt(app);
        app.container.listen(openChatModelShownProvider, (_, _) {});
        if (!early) {
          await pumpEventQueue();
          check(app.container.read(openChatModelShownProvider)).equals((
            pending: false,
            own: 'pier',
          ));
        }
        final sending = sendsWith(app);
        await pumpEventQueue();
        if (early) read.complete();
        final model = await sending;
        check(asked).deepEquals(['pier']);
        final now = agreed ? 'pier' : 'gate';
        check(app.container.read(hermesConfigProvider).connectionId)
            .equals(now);
        check(model).isNotNull().has(isHermesModel, 'Hermes').isTrue();
        check(model!.name).equals(now);
        check(openChatIsOnAnotherHermesConnection(app.container))
            .equals(!agreed);

        // Taken there, the chat is on the one that was kept.
        answererToNote(app.container, [model])(
          app.container.read(activeConversationProvider)!,
          store,
        );
        await pumpEventQueue();
        final shown = app.container.read(openChatModelShownProvider);
        check(shown.own ?? selected(app)?.name).equals(now);
      });
    }

    test('Hermes: is on the server\'s while its gateway waits for a sign-in, '
        'and that is not said before its secrets are read', () async {
      final before = await begin();
      before.discovery.list(const []);
      await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));

      final app = await begin(signsIn: true);
      app.discovery.list(const []);
      final loading = app.container.read(hermesSecretsLoadingProvider.notifier)
        ..set(true);
      openIt(app);
      app.container.listen(openChatModelShownProvider, (_, _) {});
      await pumpEventQueue();
      check(app.container.read(openChatModelShownProvider).pending).isTrue();
      loading.set(false);
      check((await sendsWith(app))?.id).equals(_accountDefault.id);
    });

    test('is not moved to a connection of the account whose model has the id '
        'its server knows it by, while its own does not offer it', () async {
      final kept = openWebUiDirectConnectionsProvider.overrideWith(
        () => _Connections([profileOf('other')]),
      );
      final before = await begin(version: '0.13.3', more: [kept]);
      final local = mint(before, 'local');
      before.discovery.list([local]);
      void openShared(ModelsApp app) => open(
        app,
        withChatStorageProvenance(_chat('shared'), ChatStorageKind.openWebUi),
      );
      openShared(before);
      await pumpEventQueue();
      check(
        applyChatModelPick(
          before.container,
          local,
          target: captureChatSendOwner(before.container),
        ),
      ).isTrue();
      await pumpEventQueue();
      before.container.dispose();
      await pumpEventQueue();

      final app = await begin(version: '0.13.3', more: [kept]);
      await app.container.read(openWebUiDirectConnectionsProvider.future);
      final other = app.registry.replaceProfileModels(
        profileOf('other'),
        [DirectRemoteModel(id: 'shared')],
        source: DirectModelSource.openWebUi,
        openWebUiUrlIndex: 0,
      ).single;
      app.discovery.list([other]);
      await pumpEventQueue();
      app.container.read(selectedModelProvider.notifier).show(other);
      openShared(app);
      await pumpEventQueue();
      await refused(app);
    });

    test('is on the server\'s while the connection is off or removed, and on '
        'it again once that is back', () async {
      final before = await begin();
      final local = mint(before, 'local');
      before.discovery.list([local]);
      await pickAndEnd(before, local);

      final app = await begin(connections: const []);
      final again = mint(app, 'local');
      app.discovery.list(const []);
      openIt(app);
      check((await sendsWith(app))?.id).equals(_accountDefault.id);
      final saved = app.container.read(
        directConnectionProfilesProvider.notifier,
      ) as _Saved;
      saved.now([profileOf('local').copyWith(enabled: false)]);
      check((await sendsWith(app))?.id).equals(_accountDefault.id);
      saved.now([profileOf('local')]);
      app.discovery.list([again]);
      check(await sendsWith(app)).identicalTo(again);
    });

    test('Hermes: is on the server\'s while Hermes is off', () async {
      final before = await begin();
      before.discovery.list(const []);
      await pickAndEnd(before, hermesSyntheticModel(name: 'pier'));

      final app = await begin(hermes: false);
      app.discovery.list(const []);
      openIt(app);
      check((await sendsWith(app))?.id).equals(_accountDefault.id);
      (app.container.read(hermesConfigProvider.notifier) as _TwoAgents).turn(
        on: true,
      );
      await pumpEventQueue();
      check(await sendsWith(app))
          .isNotNull()
          .has(isHermesModel, 'Hermes')
          .isTrue();
    });

    test('is not moved to the server\'s where the connection is there but '
        'does not offer the model now', () async {
      final before = await begin();
      final local = mint(before, 'local');
      before.discovery.list([local]);
      await pickAndEnd(before, local);

      final app = await begin();
      app.discovery.list(const []);
      openIt(app);
      await pumpEventQueue();
      await refused(app);
    });

    test('is on the server\'s for good once that is picked in it', () async {
      final before = await begin();
      final local = mint(before, 'local');
      before.discovery.list([local]);
      await pickAndEnd(before, local);

      final then = await begin();
      then.discovery.list([mint(then, 'local')]);
      await then.container.read(modelsProvider.notifier).refresh();
      await pickAndEnd(then, _accountDefault);

      final app = await begin();
      app.discovery.list([mint(app, 'local')]);
      openIt(app);
      check((await sendsWith(app))?.id).equals(_accountDefault.id);
    });
  });
}
