import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_model_choice.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/direct_connections/providers/direct_mcp_rest.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/features/direct_connections/models/direct_connection_profile.dart'
    show kAppleOnDeviceProfileId;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_model.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_message_mapper.dart'
    show hermesMessagesToChatMessages;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart';
import 'package:conduit_core/features/navigation/providers/conversation_selection.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/ports/ports.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_core/providers/primary_account_providers.dart';
import 'package:conduit_core/providers/primary_account_switcher.dart';
import 'package:conduit_core/testing.dart' show FakeLibreChatResponse;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'core.dart';
import 'fake_hermes_server.dart';
import 'fake_librechat_chat.dart';
import 'fake_owui_auth_server.dart';
import 'online.dart';
import 'scripted_openai.dart';
import 'until.dart';

/// Who can answer a chat: [harbour] is a second Open WebUI server, with an account of
/// its own, whose chats have the same ids as the first one's.
enum Backend { openWebUi, harbour, libreChat, pier, quay, apple, hermes }

/// A chat of the walk, and what its requests must and may hold.
final class WalkChat {
  WalkChat(this.backend, this.number);
  final Backend backend;
  final int number;

  /// In every question of this chat, and in no other's.
  String get mark => 'mark-${backend.name}-$number';

  /// In its system prompt.
  String get rules => 'rules-${backend.name}-$number';

  /// As it was when it was made.
  Conversation? last;

  @override
  String toString() => '${backend.name}-$number';
}

/// The phone's core with an account of Open WebUI and one of LibreChat, two
/// Direct connections, Apple's on-device model and Hermes, each a stand-in
/// that keeps what it is sent.
final class EveryBackend {
  EveryBackend._(this.folder, this.directHere, this.mac);

  /// Whether it is the Mac's daemon, with no chat of its own open.
  final bool mac;

  /// Whether chats of Direct connections stay on this device; else they are the
  /// account's.
  final bool directHere;

  /// Whether the test says what can be reached ([SetOnline]).
  bool saysOnline = false;

  final Directory folder;
  final preferences = InMemoryKeyValueStore();
  final secrets = InMemorySecureKeyValueStore();
  late final Map<Backend, FakeOwuiAuthServer> owuis;
  late final FakeLibreChatChat libreChat;
  late final FakeHermesServer gateway;
  late final Map<Backend, ScriptedOpenAi> providers;
  final apple = <AppleGeneration>[];
  final libreAsked = <Map<String, dynamic>>[];
  late String libreAccount;
  final owuiAccounts = <Backend, String>{};
  final models = <Backend, String>{};

  late CoreRuntime runtime;
  late EventBus events;
  late TurnsService turns;
  late AccountsService accounts;
  late LibreChatService libre;

  /// The Mac's.
  late ProtocolServices services;
  RpcSession? _session;
  json_rpc.Peer? _window;

  /// What a window of the Mac's asks of the daemon.
  Future<Map<String, dynamic>> ask(String method, Object params) async =>
      ((await _window!.sendRequest(
                method,
                jsonDecode(jsonEncode(params)),
              ))
              as Map)
          .cast<String, dynamic>();
  late NotifierProvider<ConversationSelectionController, ConversationSelectionState>
  selection;
  ProviderContainer get app => runtime.container;

  /// What each was sent, oldest first, as text.
  Map<Backend, List<String>> get received => {
    for (final MapEntry(:key, :value) in owuis.entries)
      key: [for (final it in value.chats.completions) jsonEncode(it)],
    Backend.libreChat: [for (final it in libreAsked) jsonEncode(it)],
    Backend.pier: [for (final it in providers[Backend.pier]!.bodies) jsonEncode(it)],
    Backend.quay: [for (final it in providers[Backend.quay]!.bodies) jsonEncode(it)],
    Backend.apple: [for (final it in apple) jsonEncode(it.toJson())],
    Backend.hermes: [
      for (final it in gateway.runRequests) jsonEncode(it),
      for (final it in gateway.responseRequests) jsonEncode(it),
    ],
  };

  /// [before] the app has read anything of the servers.
  static Future<EveryBackend> start({
    bool directHere = true,
    bool mac = false,
    bool saysOnline = false,
    void Function(Map<Backend, FakeOwuiAuthServer> owuis)? before,
  }) async {
    final folder = Directory.systemTemp.createTempSync('every-backend');
    final it = EveryBackend._(folder, directHere, mac)
      ..saysOnline = saysOnline;
    await it._servers();
    before?.call(it.owuis);
    await it.startApp();
    await it._signIn();
    addTearDown(() async {
      await it.stopApp();
      folder.deleteSync(recursive: true);
    });
    return it;
  }

  Future<void> _servers() async {
    owuis = {
      for (final it in [Backend.openWebUi, Backend.harbour])
        it:
            await FakeOwuiAuthServer.start(
                users: const {
                  'ada@example.com': (
                    id: 'user-ada',
                    name: 'Ada',
                    password: 'pw-ada',
                  ),
                },
              )
              ..models = ['model-${it.name}', 'shared-model']
              ..permissions = {
                'chat': {'controls': true, 'system_prompt': true, 'params': true},
              }
              ..tools = [
                for (final n in [1, 2])
                  {'id': 'tool-${it.name}-$n', 'name': 'Tool $n', 'meta': const {}},
              ],
    };
    for (final it in owuis.values) {
      addTearDown(it.close);
    }
    libreChat = await FakeLibreChatChat.start();
    addTearDown(libreChat.close);
    libreChat.fake.addUser(email: 'avery@example.com', password: 'pw-avery');
    var conversations = 0;
    final streams = <String, String>{};
    libreChat.fake
      ..on('POST', '/api/agents/chat/([^/]+)', (request, match) {
        final body = (request.data as Map).cast<String, dynamic>();
        libreAsked.add(body);
        final id =
            body['conversationId'] as String? ?? 'conv-${++conversations}';
        final known = libreChat.fake.conversations.containsKey(id);
        if (!known) libreChat.fake.addConversation(id);
        final question = body['messageId'] as String? ?? 'q-${libreAsked.length}';
        final answer = 'a-${libreAsked.length}';
        final text = 'Answer to: ${body['text']}';
        libreChat.fake.messages[id]!.addAll([
          {
            'messageId': question,
            'conversationId': id,
            'parentMessageId': body['parentMessageId'],
            'text': body['text'],
            'isCreatedByUser': true,
            'sender': 'User',
          },
          {
            'messageId': answer,
            'conversationId': id,
            'parentMessageId': question,
            'text': text,
            'isCreatedByUser': false,
            'sender': 'llama3.2',
            'model': 'llama3.2',
            'endpoint': 'Ollama',
          },
        ]);
        String frame(Map<String, dynamic> json) =>
            'event: message\ndata: ${jsonEncode(json)}\n\n';
        streams[id] =
            frame({
              'created': true,
              'message': {
                'messageId': question,
                'conversationId': id,
                'parentMessageId': body['parentMessageId'],
                'text': body['text'],
                'isCreatedByUser': true,
              },
            }) +
            frame({
              'final': true,
              'conversation': libreChat.fake.conversations[id],
              'requestMessage': {
                'messageId': question,
                'conversationId': id,
                'parentMessageId': body['parentMessageId'],
                'text': body['text'],
                'isCreatedByUser': true,
              },
              'responseMessage': {
                'messageId': answer,
                'conversationId': id,
                'parentMessageId': question,
                'text': text,
                'content': [
                  {'type': 'text', 'text': text},
                ],
              },
            });
        return FakeLibreChatResponse.json({
          'streamId': id,
          'conversationId': id,
          'generationCreatedAt': 42,
          'status': 'started',
        });
      })
      ..on(
        'GET',
        '/api/agents/chat/stream/(.+)',
        (request, match) => FakeLibreChatResponse(
          200,
          contentType: 'text/event-stream',
          stream: Stream.value(utf8.encode(streams[match.group(1)!] ?? (throw StateError('no stream ${match.group(0)}')))),
        ),
      );
    gateway = await FakeHermesServer.start();
    addTearDown(gateway.close);
    providers = {
      for (final it in [Backend.pier, Backend.quay])
        it: await ScriptedOpenAi.start(),
    };
    for (final provider in providers.values) {
      addTearDown(provider.close);
    }
  }

  /// The app starts, over what the last run of it left.
  Future<void> startApp() async {
    runtime = await startTestCore(
      folder,
      preferences: preferences,
      secureStore: secrets,
      overrides: [if (saysOnline) onlineIsTheTests],
    );
    events = EventBus();
    holdAppChat(runtime);
    app.listen(chatMessagesProvider, (_, _) {});
    app.listen(chatDraftQueueProvider, (_, _) {});
    app.listen(modelsProvider, (_, _) {});
    app.listen(selectedModelProvider, (_, _) {});
    app.listen(defaultModelAutoSelectionProvider, (_, _) {});
    selection =
        NotifierProvider<
          ConversationSelectionController,
          ConversationSelectionState
        >(ConversationSelectionController.new);
    if (mac) {
      final services = this.services = ProtocolServices(
        events: events,
        system: SystemService(
          paths: testDaemonPaths,
          platform: 'macos',
          daemonVersion: '0.0.0-test',
          requestStop: (_) {},
        ),
        ports: ProtocolHostPorts(window: runtime.window),
      );
      services.attach(app);
      final pipe = StreamChannelController<String>(sync: true);
      _session = RpcSession(
        sessionId: 'window',
        channel: pipe.local,
        system: SystemService(
          paths: testDaemonPaths,
          platform: 'macos',
          daemonVersion: '0.0.0-test',
          requestStop: (_) {},
        ),
        events: events,
        services: () => services.core,
      );
      unawaited(_session!.listen());
      _window = json_rpc.Peer(pipe.foreign);
      unawaited(_window!.listen());
      await ask(
        ConduitMethods.systemHandshake,
        HandshakeRequest(
          protocolVersion: kConduitProtocolVersion,
          clientName: 'test',
          clientVersion: '0.0.0',
          windowKind: WindowKind.headless,
          locale: 'en',
        ),
      );
      turns = services.turns;
      accounts = services.accounts;
      libre = services.libreChat;
    } else {
      turns = TurnsService(app, events, followsAppChat: true);
      accounts = AccountsService(app, events: events, turns: turns);
      libre = LibreChatService(app, events: events, accounts: accounts);
    }
    _mac(
      mac
          ? services.apple
          : AppleModelsService(
              app,
              bridge: runtime.window.apple..bind(events),
            ),
    );
  }

  Future<void> stopApp() async {
    if (mac) {
      await _window?.close();
      await services.closeTransports();
      await services.dispose();
    } else {
      await turns.dispose();
      accounts.dispose();
    }
    await runtime.dispose();
  }

  /// The system ends the app, and the user opens it again.
  Future<void> restart() async {
    await stopApp();
    await startApp();
    await listed(models[Backend.pier]!);
    await listed(models[Backend.apple]!);
  }

  void _mac(AppleModelsService service) {
    var order = 0;
    void report(AppleReport it) =>
        service.report(it.copyWith(order: ++order), from: 'mac');
    events.attach('mac', (envelope) {
      if (envelope.event != ConduitEvents.appleCommand) return;
      final command = AppleCommand.fromJson(envelope.payload);
      scheduleMicrotask(() async {
        switch (command.kind) {
          case AppleCommandKind.status:
            report(
              AppleReport(
                id: command.id,
                status: const AppleEngineStatus(
                  availability: AppleAvailability.available,
                  contextSize: 4096,
                  supportsCurrentLocale: true,
                ),
              ),
            );
          case AppleCommandKind.start:
            final request = command.request!;
            apple.add(request);
            report(AppleReport(id: command.id));
            report(
              AppleReport(
                kind: AppleReportKind.content,
                runId: request.runId,
                content: 'Yes.',
                seq: 1,
              ),
            );
            report(
              AppleReport(
                kind: AppleReportKind.done,
                runId: request.runId,
                seq: 2,
              ),
            );
          case AppleCommandKind.cancel || AppleCommandKind.toolResult:
            report(AppleReport(id: command.id));
        }
      });
    });
    report(const AppleReport(kind: AppleReportKind.ready, supported: true));
  }

  /// Model [id], once it is listed.
  Future<Model> listed(String id) => _listed((it) => it == id);

  Future<Model> _listed(bool Function(String id) matches) {
    final found = Completer<Model>();
    final watch = app.listen(modelsProvider, (_, next) {
      final model = next.value?.where((it) => matches(it.id)).firstOrNull;
      if (model != null && !found.isCompleted) found.complete(model);
    }, fireImmediately: true);
    return found.future
        .timeout(
          const Duration(seconds: 15),
          onTimeout: () => throw StateError(
            'not listed; there are '
            '${app.read(modelsProvider).value?.map((it) => it.id).toList()}',
          ),
        )
        .whenComplete(watch.close);
  }

  Future<void> _signIn() async {
    final direct = DirectService(app);
    await direct.setHistory(localOnly: directHere);
    for (final it in providers.keys) {
      final saved = await direct.save(
        DirectConnectionEdit(
          name: it.name,
          kind: DirectKind.openai,
          baseUrl: providers[it]!.baseUrl,
          manualModelIds: const ['scripted-model'],
        ),
      );
      final connection = saved.connections.firstWhere(
        (connection) => connection.name == it.name,
      );
      models[it] = DirectModelId.encode(connection.id, 'scripted-model');
    }
    final hermes = HermesService(app, events: events);
    await hermes.saveSettings(
      HermesSettingsEdit(baseUrl: gateway.baseUrl, apiKey: gateway.key),
    );
    await libre.signIn(
      LibreChatSignIn(
        url: libreChat.url,
        email: 'avery@example.com',
        password: 'pw-avery',
      ),
    );
    libreAccount = (await accounts.list()).activeLibreChatAccountId!;
    models[Backend.libreChat] = FakeLibreChatChat.model;
    await listed(FakeLibreChatChat.model);
    for (final it in [Backend.harbour, Backend.openWebUi]) {
      final auth = AuthService(app);
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: it.name, url: owuis[it]!.url),
          force: true,
        ),
      );
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      auth.dispose();
      owuiAccounts[it] = (await accounts.list()).activeAccountId!;
      await accountStorageOpen(runtime);
      models[it] = 'model-${it.name}';
      await listed(models[it]!);
    }
    models[Backend.hermes] = (await _listed(
      (id) => id.startsWith(kHermesModelIdPrefix),
    )).id;
    models[Backend.apple] = (await _listed(
      (id) =>
          DirectModelId.decode(id)?.profileId == kAppleOnDeviceProfileId,
    )).id;
  }

  /// Whether the Chats tab is the account's that [backend]'s chats are in.
  bool shows(Backend backend) => switch (backend) {
    Backend.openWebUi || Backend.harbour =>
      !_onLibreChat &&
          app.read(primaryAccountProvider).id == owuiAccounts[backend],
    Backend.libreChat => _onLibreChat,
    _ => true,
  };
  bool get _onLibreChat =>
      app.read(primaryAccountKindProvider) == PrimaryAccountKind.libreChat;

  Future<void> switchTo(Backend account) async {
    if (shows(account)) return;
    final switcher = app.read(primaryAccountSwitcherProvider);
    if (account == Backend.libreChat) {
      await switcher.useLibreChat(libreAccount, force: true);
    } else {
      await switcher.useOpenWebUi(owuiAccounts[account]!, force: true);
      await accountStorageOpen(runtime);
    }
    await listed(models[account]!);
  }

  // What the phone's pages do.

  /// New Chat, on the model of [chat] picked by hand.
  Future<void> begin(WalkChat chat) async {
    await switchTo(chat.backend);
    final model = await listed(models[chat.backend]!);
    if (mac) {
      final sent = await ask(
        ConduitMethods.turnsSend,
        SendTurn(
          text: '${chat.mark} q0',
          model: model.id,
          picked: model.id,
          chatParams: owuis.containsKey(chat.backend)
              ? {'system': chat.rules}
              : null,
        ),
      );
      await syncAtRest(runtime);
      await quiet(sent['chatId'] as String);
      chat.last = await turns.readChat(sent['chatId'] as String);
      return;
    }
    startNewChat(app);
    chooseModelByHand(app, model);
    app
        .read(pendingOpenWebUiChatSettingsProvider.notifier)
        .replace({'system': chat.rules});
  }

  /// A tap on [chat] in the list; with [byId] by a link, a widget, a notification or
  /// a shortcut, which know only its id.
  Future<void> open(WalkChat chat, {bool byId = false}) async {
    final last = chat.last!;
    if (chat.backend == Backend.hermes) return _openHermes(last);
    await switchTo(chat.backend);
    final controller = app.read(selection.notifier);
    if (byId) {
      await controller.selectById(last.id);
    } else {
      await controller.select(last.copyWith(messages: const []));
    }
  }

  /// As `openHermesSessionReading` does, with the same guard.
  Future<void> _openHermes(Conversation last) async {
    final navigation = app.read(hermesSessionNavigationEpochProvider.notifier);
    final (:epoch, :cancelToken) = navigation.beginOpen();
    final id = last.metadata['hermesSessionId'] as String;
    try {
      final service = app.read(hermesApiServiceProvider)!;
      final raw = await service.getSessionMessages(id, cancelToken: cancelToken);
      var model = hermesSyntheticModel(name: service.config.name);
      model =
          hermesSessionChatModel(await app.read(modelsProvider.future)) ??
          model;
      if (cancelToken.isCancelled ||
          epoch != app.read(hermesSessionNavigationEpochProvider)) {
        return;
      }
      app.read(hermesActiveSessionProvider.notifier).set(id);
      openHermesChat(
        app.read,
        markNativeHermesConversation(
          last.copyWith(
            model: model.id,
            messages: hermesMessagesToChatMessages(raw, modelId: model.id),
          ),
        ),
        model,
      );
    } finally {
      navigation.finishOpen(cancelToken);
    }
  }

  /// Once the Mac writes no answer in chat [id] any more.
  Future<void> quiet(String id) =>
      untilPublished(events, () => !turns.isRunning(id));

  Conversation? get shown => app.read(activeConversationProvider);

  /// Send, as the chat page has it.
  Future<void> press(String text) async {
    final owner = captureChatSendOwner(app);
    if (app.read(selectedModelProvider) == null) {
      final model = await takeModelForSend(
        app,
        owner,
        stillSends: () => chatSendTrayIsCurrent(app, owner),
      );
      if (model != ModelForSend.taken) throw StateError('no model: $model');
    }
    final preparing = prepareChatTurnBackend(
      app,
      temporary: owner.temporary,
      question: owner.question,
      model: owner.model,
    );
    if (preparing != null) await preparing;
    final tools = app.read(toolIdsInUseProvider);
    await durableSend(
      app,
      text,
      null,
      toolIds: tools.isEmpty ? null : tools,
      askedBy: owner,
      backendPrepared: true,
    );
  }

  /// Once no answer is written any more.
  Future<void> answered() async {
    final done = Completer<void>();
    final watch = app.listen(isChatStreamingProvider, (_, streaming) {
      if (!streaming && !done.isCompleted) done.complete();
    }, fireImmediately: true);
    await done.future.timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw StateError('an answer does not end'),
    );
    watch.close();
  }
}
