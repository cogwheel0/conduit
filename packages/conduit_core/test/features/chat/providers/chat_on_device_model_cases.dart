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
  _TwoAgents(this.inUse, {this.on = true});
  final String inUse;
  final bool on;

  @override
  HermesConfig build() => HermesConfig(
    enabled: on,
    baseUrl: 'https://$inUse.example',
    apiKey: 'synthetic',
    connectionId: inUse,
    name: inUse,
  );

  @override
  List<HermesConnectionProfile> get connections => [
    for (final id in ['pier', 'gate'])
      HermesConnectionProfile(
        id: id,
        name: id,
        baseUrl: 'https://$id.example',
        documentTrustPrincipalId: id,
      ),
  ];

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
      bool apple = false,
      List<String> connections = const ['local'],
      Future<void>? notesAfter,
    }) async {
      final app = await start(
        signedIn: true,
        database: store,
        hermes: () => _TwoAgents(agent, on: hermes),
        overrides: [
          // One that keeps no connections of its own.
          backendConfigProvider.overrideWith(() => _Config('0.14.3')),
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
        app.container.listen(openChatModelPendingProvider, (_, pending) {
          if (!pending) named.add(selected(app)?.name);
        });
        check(app.container.read(openChatModelPendingProvider)).isFalse();
        openIt(app);
        await pumpEventQueue();
        check(app.container.read(openChatModelPendingProvider)).isTrue();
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
        check(app.container.read(openChatModelPendingProvider)).isFalse();
        check(named).deepEquals([name]);
      });
    }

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
