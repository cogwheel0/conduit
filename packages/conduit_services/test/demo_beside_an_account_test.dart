@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider;
import 'package:conduit_core/features/chat/providers/chat_model_choice.dart'
    show chooseModelByHand;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show isHermesModel;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show markNativeHermesConversation;
import 'package:conduit_core/features/librechat/models/librechat_model.dart'
    show isLibreChatModel;
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/features/librechat/providers/librechat_model_providers.dart'
    show libreChatModelCatalogProvider;
import 'package:conduit_core/features/librechat/providers/librechat_providers.dart';
import 'package:conduit_core/features/librechat/services/librechat_auth_service.dart';
import 'package:conduit_core/features/navigation/models/sidebar_navigation_model.dart';
import 'package:conduit_core/features/navigation/providers/sidebar_availability_provider.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/demo_models.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/backend_mode_providers.dart';
import 'package:conduit_core/providers/demo_mode.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/testing/still_time.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/misc.dart' show ProviderListenable;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_server.dart';
import 'support/fake_librechat_chat.dart';
import 'support/fake_openai.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/step_clock.dart';

/// The ways in which a demo is over for good.
final _waysOut = <(String, Future<void> Function(ProviderContainer))>[
  ('signed out of', (container) => switchDemo(container, on: false)),
  (
    'ended for a connection',
    (container) => endDemoForConnection(container, PreferredBackend.direct),
  ),
];

/// What was there before the demo: how often it was asked anything, which of the
/// models is its own, and its client.
typedef _Backend = ({
  int Function() asked,
  bool Function(Model model) offers,
  Object? Function() client,
});

/// The demo entered from a chat of an account or a connection that is in use.
void main() {
  late ProviderContainer container;
  late DraftsService drafts;
  late TurnsService turns;
  late ChatsService chats;
  late FakeOwuiAuthServer owui;
  final clock = StepClock();

  setUp(() async {
    final folder = Directory.systemTemp.createTempSync('demo-beside');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    container = runtime.container;
    turns = TurnsService(
      container,
      EventBus(),
      now: clock.now,
      pause: clock.pause,
    );
    addTearDown(turns.dispose);
    chats = ChatsService(container, events: EventBus())..turns = turns;
    addTearDown(chats.dispose);
    drafts = DraftsService(container, temporary: turns.temporary);
  });

  /// Once the account's storage is open, which takes its words only then.
  Future<void> opens(ProviderListenable<Object?> storage) async {
    final open = Completer<void>();
    final watch = container.listen(storage, (_, now) {
      if (now != null && !open.isCompleted) open.complete();
    }, fireImmediately: true);
    await open.future;
    watch.close();
  }

  Future<_Backend> openWebUi() async {
    final server = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw'),
      },
    );
    addTearDown(server.close);
    owui = server;
    server.models = const ['tide-model'];
    final accounts = AccountsService(container, events: EventBus());
    addTearDown(accounts.dispose);
    await accounts.add(
      AddAccount(server: ServerDraft(name: 'Studio', url: server.url)),
    );
    final auth = AuthService(container);
    addTearDown(auth.dispose);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw'),
    );
    await opens(appDatabaseProvider);
    return (
      asked: () => server.requests.length,
      offers: (model) => model.id == 'tide-model',
      client: () => container.read(apiServiceProvider),
    );
  }

  Future<_Backend> libreChat() async {
    final server = await FakeLibreChatChat.start();
    addTearDown(server.close);
    server.fake.addUser(email: 'avery@example.com', password: 'pw');
    final address = LibreChatServer(baseUrl: server.url);
    final signIn = LibreChatAuthService(address);
    addTearDown(signIn.close);
    final signedIn = await signIn.signIn(
      email: 'avery@example.com',
      password: 'pw',
    ) as LibreChatSignedIn;
    final account = await container
        .read(libreChatAccountsProvider)
        .saveSignedIn(server: address, session: signedIn.session);
    final accounts = AccountsService(container, events: EventBus());
    addTearDown(accounts.dispose);
    await accounts.switchTo(AccountRef(accountId: account.id));
    container
      ..listen(libreChatSessionProvider, (_, _) {})
      ..listen(libreChatModelCatalogProvider, (_, _) {});
    await container.read(libreChatSessionProvider.future);
    await container.read(libreChatModelCatalogProvider.future);
    await opens(libreChatDatabaseProvider);
    return (
      asked: () => server.fake.requests.length,
      offers: isLibreChatModel,
      client: () => container.read(libreChatApiServiceProvider),
    );
  }

  Future<_Backend> hermes() async {
    final server = await FakeHermesServer.start();
    addTearDown(server.close);
    final config = container.read(hermesConfigProvider.notifier);
    await config.saveConnection(
      baseUrl: server.baseUrl,
      apiKeyChanged: true,
      apiKey: server.key,
    );
    await config.setEnabled(true);
    await container
        .read(primaryAccountSwitcherProvider)
        .chooseBackend(PreferredBackend.hermes);
    return (
      asked: () => server.requestHeaders.length,
      offers: isHermesModel,
      client: () => container.read(hermesApiServiceProvider),
    );
  }

  Future<_Backend> direct() async {
    final server = await FakeOpenAi.start();
    addTearDown(server.close);
    await DirectService(container).save(
      DirectConnectionEdit(
        name: 'Kiln',
        kind: DirectKind.openai,
        baseUrl: server.baseUrl,
      ),
    );
    await container
        .read(primaryAccountSwitcherProvider)
        .chooseBackend(PreferredBackend.direct);
    await container.read(directModelDiscoveryProvider.future);
    return (
      asked: () => server.requests,
      offers: (Model model) => model.name.contains('fake-model'),
      client: () => server,
    );
  }

  Conversation chat({String id = 'chat-1', Map<String, dynamic>? metadata}) =>
      Conversation(
        id: id,
        title: 'Tides',
        createdAt: DateTime.utc(2026, 12, 31),
        updatedAt: DateTime.utc(2026, 12, 31),
        messages: [
          ChatMessage(
            id: 'question',
            role: 'user',
            content: 'When is low tide?',
            timestamp: DateTime.utc(2026, 12, 31),
          ),
        ],
        metadata: metadata ?? const {},
      );

  final cases = <(String, Future<_Backend> Function(), Conversation)>[
    (
      'an Open WebUI account',
      openWebUi,
      withChatStorageProvenance(chat(), ChatStorageKind.openWebUi),
    ),
    (
      'a LibreChat account',
      libreChat,
      withChatStorageProvenance(chat(), ChatStorageKind.libreChat),
    ),
    (
      'a Hermes agent',
      hermes,
      markNativeHermesConversation(
        chat(
          id: 'local:hermes_s-1',
          metadata: const {'backend': 'hermes', 'hermesSessionId': 's-1'},
        ),
      ),
    ),
    (
      'a model provider',
      direct,
      withChatStorageProvenance(
        chat(id: 'direct-local:tides'),
        ChatStorageKind.directLocal,
      ),
    ),
  ];

  for (final (what, connect, open) in cases) {
    for (final inChat in [true, false]) {
      test('beside $what, entered from ${inChat ? 'one of its chats' : 'a new '
          'chat on its model'}, the demo has nothing of it and asks it nothing',
          () async {
        final backend = await connect();
        await pumpEventQueue(times: 200);
        final models = await container.read(modelsProvider.future);
        final its = models.where(backend.offers).first;
        final saved = await drafts.save(const DraftSave(text: 'And high tide?'));
        check(saved.stored).isTrue();
        if (inChat) container.read(activeConversationProvider.notifier).set(open);
        chooseModelByHand(container, its);
        await pumpEventQueue(times: 200);
        check(backend.client()).isNotNull();
        final tabs = visibleSidebarTabs(
          container.read(sidebarTabAvailabilityProvider),
        );

        await switchDemo(container, on: true);
        check(container.read(activeConversationProvider)).isNull();
        await container.read(modelsProvider.future);
        await container.read(defaultModelProvider.future);
        await pumpEventQueue(times: 200);
        final asked = backend.asked();

        if (what != 'a model provider') check(backend.client()).isNull();
        check(visibleSidebarTabs(container.read(sidebarTabAvailabilityProvider)))
            .deepEquals([SidebarTabId.chats]);
        check(container.read(modelsProvider).requireValue.map((it) => it.id))
            .deepEquals(demoModels.map((it) => it.id));
        check(demoModels).contains(container.read(selectedModelProvider)!);
        check((await drafts.get(const DraftRef())).text).equals('');

        final time = StillTime();
        final sent = await clock.during(
          time.run(() => turns.send(const SendTurn(text: 'Show me code'))),
        );
        await pumpEventQueue(times: 200);
        final stopped = time.run(() => turns.stop(sent.chatId));
        await pumpEventQueue();
        time.tick();
        await stopped;
        final answered = (await chats.get(sent.chatId))!;
        check(answered.messages.map((message) => message.role))
            .deepEquals(['user', 'assistant']);
        check(backend.asked()).equals(asked);

        await switchDemo(container, on: false);
        await pumpEventQueue(times: 200);
        check(container.read(activeConversationProvider)).isNull();
        check(backend.client()).isNotNull();
        check(visibleSidebarTabs(container.read(sidebarTabAvailabilityProvider)))
            .deepEquals(tabs);
        check((await container.read(modelsProvider.future)).where(backend.offers))
            .isNotEmpty();
        await container.read(defaultModelProvider.future);
        if (what == 'an Open WebUI account') await opens(appDatabaseProvider);
        check((await drafts.get(const DraftRef())).text).equals('And high tide?');
      });
    }
  }

  for (final (where, inChat) in [('a new chat', false), ('its chat', true)]) {
    test('a demo model picked in $where goes with the demo, before the '
        "account's list is read again", () async {
      final backend = await openWebUi();
      await container.read(modelsProvider.future);
      await switchDemo(container, on: true);
      final demo = await container.read(modelsProvider.future);
      await container.read(defaultModelProvider.future);
      if (inChat) {
        final welcome = await container.read(conversationsProvider.future);
        container.read(activeConversationProvider.notifier).set(welcome.first);
      }
      chooseModelByHand(container, demo.last);
      await pumpEventQueue();
      check(container.read(selectedModelProvider)?.id).equals(demo.last.id);

      final list = owui.holdModels = Completer<void>();
      addTearDown(() => list.isCompleted ? null : list.complete());
      owui.modelsAsked = Completer<void>();
      await switchDemo(container, on: false);
      final models = container.read(modelsProvider.future);
      final usual = container.read(defaultModelProvider.future);
      await owui.modelsAsked.future;
      await pumpEventQueue(times: 200);
      // Once it is read, the list may put this right by itself.
      check(container.read(isManualModelSelectionProvider)).isFalse();
      final shown = container.read(selectedModelProvider)?.id;
      check(demo.where((model) => model.id == shown)).isEmpty();
      list.complete();
      await models;
      await usual;
      await pumpEventQueue();
      check(container.read(selectedModelProvider))
          .isNotNull()
          .has(backend.offers, "is the account's")
          .isTrue();
    });
  }

  for (final (how, leave) in _waysOut) {
    test('a model a window picked in one demo is not the next one\'s, nor the '
        "account's, whose own pick stays, $how", () async {
      await openWebUi();
      owui.models = const ['tide-model', 'reef-model'];
      container.invalidate(modelsProvider);
      await readSettled(container, modelsProvider.future);
      final models = ModelsService(container, scopeOf: turns.scopeOf);
      Future<String?> picked({String? chatId}) async =>
          (await models.list(ModelListQuery(chatId: chatId))).selectedId;
      Future<void> enter() async {
        await switchDemo(container, on: true);
        await readSettled(container, modelsProvider.future);
        await readSettled(container, defaultModelProvider.future);
        await pumpEventQueue(times: 200);
      }

      await models.select('reef-model');
      check(await picked()).equals('reef-model');

      await enter();
      final usual = await picked();
      check(demoModels.map((model) => model.id)).contains(usual!);
      final other = demoModels.map((it) => it.id).lastWhere((id) => id != usual);
      final welcome =
          (await readSettled(container, conversationsProvider.future)).first.id;
      final usualThere = await picked(chatId: welcome);
      final otherThere = demoModels
          .map((it) => it.id)
          .lastWhere((id) => id != usualThere);
      await models.select(other);
      await models.select(otherThere, chatId: welcome);
      check(await picked()).equals(other);
      check(await picked(chatId: welcome)).equals(otherThere);

      await leave(container);
      await readSettled(container, modelsProvider.future);
      await readSettled(container, defaultModelProvider.future);
      await pumpEventQueue(times: 200);
      check(await picked()).equals('reef-model');

      await enter();
      check(await picked()).equals(usual);
      check(await picked(chatId: welcome)).equals(usualThere);
    });
  }

  for (final (how, leave) in _waysOut) {
    test('a chat begun in the demo is still there when the list is read again, '
        'and the next demo starts without it, $how', () async {
      await switchDemo(container, on: true);
      await container.read(defaultModelProvider.future);
      final time = StillTime();
      final sent = await clock.during(
        time.run(() => turns.send(const SendTurn(text: 'Show me code'))),
      );
      final stopped = time.run(() => turns.stop(sent.chatId));
      await pumpEventQueue();
      time.tick();
      await stopped;
      Future<List<String>> listed() async => [
        for (final chat in await container.read(conversationsProvider.future))
          chat.id,
      ];
      check(await listed()).contains(sent.chatId);

      container.invalidate(conversationsProvider);
      check(await listed()).contains(sent.chatId);
      // Also where another read begins before the one before is through.
      for (var reads = 0; reads < 2; reads++) {
        container.invalidate(conversationsProvider);
        container.read(conversationsProvider);
      }
      check(await listed()).contains(sent.chatId);

      await leave(container);
      await listed();
      await switchDemo(container, on: true);
      check(await listed()).not((it) => it.contains(sent.chatId));
    });
  }
}
