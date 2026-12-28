@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        comparisonAnswerStopPermittedProvider,
        durableCompareSend,
        durableSend;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart'
    show DirectModelId;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart'
    show contextAttachmentsProvider;
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart'
    show markHermesFile;
import 'package:conduit_core/features/hermes/models/hermes_model.dart'
    show hermesSyntheticModel;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedToolIdsProvider;
import 'package:conduit_core/models/chat_comparison.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeChatIdsProvider,
        activeConversationProvider,
        defaultModelProvider,
        isManualModelSelectionProvider,
        loadConversationProvider,
        modelsProvider,
        openWebUiAuthSessionEpochProvider,
        pendingFolderIdProvider,
        selectedModelProvider,
        isTemporaryChat,
        temporaryChatEnabledProvider,
        temporaryChatEnforcedProvider,
        userPermissionsProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart' show AsyncValue, Ref;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';
import 'support/window_client.dart';

/// What a native page sends in the app's open chat beyond a plain message:
/// the temporary chat switch, a suggested follow-up while files wait in the
/// tray, Compare Models with the tray it showed, and a comparison's own Stop
/// and Merge.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late EventBus events;
  late TurnsService turns;
  late FakeOwuiAuthServer owui;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;

  /// What each send did with the app composer's tray, by file name.
  late List<String> trayLog;

  /// Runs before every outbox drain while set.
  Future<void> Function()? drainGate;

  /// Runs as the tray's files are retired, before anything else, while set.
  void Function()? onRetire;

  ComposerTraySend Function() traySend(Ref ref) => () {
    final files = <FileUploadState>[
      for (final file in ref.read(attachedFilesProvider))
        if (isSendableTrayFile(file)) file,
    ];
    final names = files.map((f) => f.fileName).join(',');
    trayLog.add('take $names'.trim());
    return (
      files: files,
      retire: () {
        onRetire?.call();
        trayLog.add('retire $names'.trim());
        ref.read(attachedFilesProvider.notifier).releaseIdentical(files);
        return Future<void>.value();
      },
      release: () async => trayLog.add('release $names'.trim()),
    );
  };

  setUp(() async {
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    trayLog = <String>[];
    drainGate = null;
    onRetire = null;
    temporary = Directory.systemTemp.createTempSync('open-chat-send');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: () async => drainGate?.call(),
      overrides: [
        composerTraySendProvider.overrideWith(traySend),
        // An account Open WebUI lets stop one answer of a comparison (an
        // admin's), which this server's users are not.
        comparisonAnswerStopPermittedProvider.overrideWith((ref) => true),
      ],
    );
    addTearDown(runtime.dispose);
    events = EventBus();
    events.attach('window', (envelope) {
      heard.add(envelope);
      waiting.removeWhere((waiter) {
        final (test, done) = waiter;
        if (!test(envelope)) return false;
        done.complete(envelope);
        return true;
      });
    });
    turns = TurnsService(runtime.container, events, followsAppChat: true);
    addTearDown(turns.dispose);
    // The app's chat page watches its temporary chat switch while it is on
    // screen, under any native page: held here as the app holds it.
    final temporarySwitch = runtime.container.listen<bool>(
      temporaryChatEnabledProvider,
      (_, _) {},
    );
    addTearDown(temporarySwitch.close);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui.models = const <String>['harbor-model', 'kiln-model'];
    owui.folders = const [
      {'id': 'folder-kiln', 'name': 'Kiln'},
    ];
    for (final id in owui.models) {
      owui.modelCapabilities[id] = const {'vision': false};
    }
    final accounts = AccountsService(
      runtime.container,
      events: events,
      turns: turns,
    );
    addTearDown(accounts.dispose);
    final auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final id = (await accounts.list()).activeAccountId!;
    final certified = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == id && !certified.isCompleted) certified.complete();
      },
      fireImmediately: true,
    );
    await certified.future;
    watch.close();
    await runtime.container
        .read(appDatabaseProvider)!
        .foldersDao
        .replaceServerFolders(owui.folders);
    final models = await readSettled(runtime.container, modelsProvider.future);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((m) => m.id == 'harbor-model'));
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future;
  }

  /// The app's own end of its answers in [chatId], and the pull it asks
  /// for: neither may outlive the test.
  Future<void> appIdle(String chatId) async {
    final idle = Completer<void>();
    final answering = runtime.container.listen<Set<String>>(
      activeChatIdsProvider,
      (_, next) {
        if (!next.contains(chatId) && !idle.isCompleted) idle.complete();
      },
      fireImmediately: true,
    );
    await idle.future;
    answering.close();
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
  }

  /// A stored chat with one question and its answer, which the app opens
  /// and a window shows.
  Future<String> glazeChatOpenInApp({
    List<String>? savedModels,
    bool answeredDirect = false,
  }) async {
    const chatId = 'chat-glaze';
    owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
    if (savedModels != null) {
      (owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>)['models'] =
          savedModels;
    }
    (owui.chats.stored[chatId]!['chat']
        as Map<String, dynamic>)['history'] = <String, dynamic>{
      'currentId': 'glaze-a',
      'messages': <String, dynamic>{
        'glaze-q': <String, dynamic>{
          'id': 'glaze-q',
          'parentId': null,
          'childrenIds': <String>['glaze-a'],
          'role': 'user',
          'content': 'How long should the glaze dry?',
          'timestamp': 1764000000,
        },
        'glaze-a': <String, dynamic>{
          'id': 'glaze-a',
          'parentId': 'glaze-q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': 'A day.',
          'model': answeredDirect ? savedModels!.first : 'harbor-model',
          if (answeredDirect)
            'metadata': <String, dynamic>{'transport': 'direct'},
          'done': true,
          'timestamp': 1764000001,
        },
      },
    };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    runtime.container
        .read(activeConversationProvider.notifier)
        .set(
          await readSettled(
            runtime.container,
            loadConversationProvider(chatId).future,
          ),
        );
    subscribeWindow(events, turns, 'window', <String>[chatId]);
    return chatId;
  }

  /// A file attached in the app's composer and uploaded as [fileId], or
  /// read [forHermes].
  FileUploadState attachUploaded(
    String name,
    String fileId, {
    bool forHermes = false,
  }) {
    final file = File('${temporary.path}/$name')
      ..writeAsBytesSync(utf8.encode(name));
    final uploaded = FileUploadState(
      file: file,
      fileName: name,
      fileSize: name.length,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: fileId,
      isImage: false,
    );
    final done = forHermes ? markHermesFile(uploaded) : uploaded;
    runtime.container.read(attachedFilesProvider.notifier)
      ..addFiles([LocalAttachment(file: file, displayName: name)])
      ..updateFileState(file.path, done);
    return done;
  }

  List<String> trayNames() => <String>[
    for (final file in runtime.container.read(attachedFilesProvider))
      file.fileName,
  ];

  /// A Direct connection's model picked in the app, its chats kept on this
  /// device: answered by the returned provider. Picked once the app's list
  /// holds it: a list still loading from before, without it, puts the
  /// account's own model back in its place.
  Future<ScriptedOpenAi> pickScriptedModel() async {
    final app = runtime.container;
    final provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(app);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    final id = DirectModelId.encode(
      saved.connections.single.id,
      'scripted-model',
    );
    final listed = Completer<Model>();
    final watch = app.listen<AsyncValue<List<Model>>>(modelsProvider, (
      _,
      next,
    ) {
      final model = next.value?.where((m) => m.id == id).firstOrNull;
      if (model != null && !listed.isCompleted) listed.complete(model);
    }, fireImmediately: true);
    app.read(selectedModelProvider.notifier).set(await listed.future);
    watch.close();
    return provider;
  }

  /// Checks that [sending] is refused with [code] and [reason].
  Future<void> refused(
    Future<Object?> sending,
    String code, [
    String? reason,
  ]) => check(sending).throws<RpcError>(
    (it) => it
      ..has((e) => e.code, 'code').equals(code)
      ..has((e) => e.args['reason'], 'reason').equals(reason),
  );

  test('a send in an open chat whose Direct model is gone is refused, and no '
      'server is asked', () async {
    final chatId = await glazeChatOpenInApp(
      savedModels: [DirectModelId.encode('gone', 'sample')],
      answeredDirect: true,
    );
    final asked = owui.chats.completions.length;

    await expectLater(
      turns.send(SendTurn(chatId: chatId, text: 'And then?', openChat: true)),
      throwsA(
        isA<RpcError>().having(
          (error) => error.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    expect(owui.chats.completions, hasLength(asked));
    expect(runtime.container.read(chatMessagesProvider), hasLength(2));
  });

  test('a message for a new chat of its own does not wait for the open '
      'chat\'s model', () async {
    // The open chat's model is in no list, and the server does not answer
    // whether it is hidden.
    await readSettled(runtime.container, defaultModelProvider.future);
    final held = owui.holdModels = Completer<void>();
    owui.modelsAsked = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    await glazeChatOpenInApp(savedModels: ['retired-model']);

    await turns.send(const SendTurn(text: 'Ask Conduit'));
    // Accepted while the open chat's model is still not known.
    expect(held.isCompleted, isFalse);
    held.complete();
    await hears((e) => e.event == ConduitEvents.turnFinished);
    // By the id the server gave it.
    await appIdle(owui.chats.stored.keys.firstWhere((id) => id != 'chat-glaze'));
    expect(owui.chats.completions.last['model'], 'harbor-model');
  });

  for (final leaves in [false, true]) {
    test('a send that names the app\'s open chat goes on in it, on its model'
        '${leaves ? ', though the app leaves it meanwhile' : ''}', () async {
      final chatId = await glazeChatOpenInApp(savedModels: ['harbor-model']);
      final models = await readSettled(runtime.container, modelsProvider.future);
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'kiln-model'));
      final sending = turns.send(SendTurn(chatId: chatId, text: 'And then?'));
      if (leaves) {
        runtime.container.read(activeConversationProvider.notifier).clear();
      }
      expect((await sending).chatId, chatId);
      await hears((e) => e.event == ConduitEvents.turnFinished);
      await appIdle(chatId);
      expect(owui.chats.completions.last['model'], 'harbor-model');
    });
  }

  for (final (what, saved, picked) in [
    ('picked in it', 'harbor-model', true),
    ('it showed, with none saved', null, false),
  ]) {
    test('a send in the app\'s open chat keeps the model $what, though the '
        'app leaves it meanwhile', () async {
      final chatId = await glazeChatOpenInApp(
        savedModels: [?saved],
      );
      final app = runtime.container;
      final models = await readSettled(app, modelsProvider.future);
      if (picked) app.read(isManualModelSelectionProvider.notifier).set(true);
      app
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'kiln-model'));
      final sending = turns.send(SendTurn(chatId: chatId, text: 'And then?'));
      app.read(activeConversationProvider.notifier).clear();
      expect((await sending).chatId, chatId);
      await hears((e) => e.event == ConduitEvents.turnFinished);
      await appIdle(chatId);
      expect(owui.chats.completions.last['model'], 'kiln-model');
    });
  }

  test('a send that names no model asks for the one the open chat was saved '
      'with, not a default the app selected since', () async {
    final chatId = await glazeChatOpenInApp(savedModels: ['harbor-model']);
    final app = runtime.container;
    final models = await readSettled(app, modelsProvider.future);
    app
        .read(selectedModelProvider.notifier)
        .set(models.firstWhere((m) => m.id == 'kiln-model'));

    await turns.send(
      SendTurn(chatId: chatId, text: 'And then?', openChat: true),
    );
    await hears((e) => e.event == ConduitEvents.turnFinished);
    await appIdle(chatId);

    expect(owui.chats.completions.last['model'], 'harbor-model');
    expect(app.read(selectedModelProvider)?.id, 'harbor-model');
  });

  Future<json_rpc.Peer> windowClient() =>
      windowClientOf(runtime, events, turns);

  for (final (left, runsOn) in [
    (false, 'kiln-model'),
    (true, 'harbor-model'),
  ]) {
    test(
      'an edit from a native page takes ${left ? 'the chat\'s own model once the app has left it' : 'the composer\'s pick in the app\'s open chat'}',
      () async {
        final chatId = await glazeChatOpenInApp(savedModels: ['harbor-model']);
        final app = runtime.container;
        final models = await readSettled(app, modelsProvider.future);
        app.read(isManualModelSelectionProvider.notifier).set(true);
        app
            .read(selectedModelProvider.notifier)
            .set(models.firstWhere((m) => m.id == 'kiln-model'));
        final client = await windowClient();
      if (left) app.read(activeConversationProvider.notifier).clear();
        await client.sendRequest(
          ConduitMethods.turnsEdit,
          EditTurn(chatId: chatId, messageId: 'glaze-q', text: 'How?').toJson(),
        );
        await hears((e) => e.event == ConduitEvents.turnFinished);
        if (!left) await appIdle(chatId);
        expect(owui.chats.completions.last['model'], runsOn);
      },
    );
  }

  for (final leavesLate in [false, true]) {
    test('a call in a chat whose Direct model is gone is refused'
        '${leavesLate ? ', though the app leaves it as the call starts' : ''}',
        () async {
      final chatId = await glazeChatOpenInApp(
        savedModels: [DirectModelId.encode('gone', 'sample')],
        answeredDirect: true,
      );
      void leave() =>
          runtime.container.read(activeConversationProvider.notifier).clear();
      if (leavesLate) {
        addTearDown(
          events.tap((event, _, payload) {
            if (event == ConduitEvents.callsChanged &&
                CallState.fromJson(payload).phase == CallPhase.starting) {
              leave();
            }
          }),
        );
      } else {
        leave();
      }
      final client = await windowClient();
      await expectLater(
        client.sendRequest(
          ConduitMethods.callsStart,
          CallStart(chatId: chatId).toJson(),
        ),
        throwsA(
          isA<json_rpc.RpcException>().having(
            (error) => RpcError.fromException(error).code,
            'code',
            ConduitErrorCodes.notFound,
          ),
        ),
      );
    });
  }

  for (final open in [true, false]) {
    test('a call asked for in ${open ? 'the app\'s open' : 'a window\'s'} chat '
        'is refused once the account changed as it starts', () async {
      final chatId = await glazeChatOpenInApp(savedModels: ['harbor-model']);
      final app = runtime.container;
      if (!open) app.read(activeConversationProvider.notifier).clear();
      addTearDown(
        events.tap((event, _, payload) {
          if (event == ConduitEvents.callsChanged &&
              CallState.fromJson(payload).phase == CallPhase.starting) {
            app.invalidate(openWebUiAuthSessionEpochProvider);
            app.read(openWebUiAuthSessionEpochProvider);
          }
        }),
      );
      final client = await windowClient();
      await expectLater(
        client.sendRequest(
          ConduitMethods.callsStart,
          CallStart(chatId: chatId).toJson(),
        ),
        throwsA(
          isA<json_rpc.RpcException>().having(
            (error) => RpcError.fromException(error).code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
    });
  }

  for (final named in [true, false]) {
    test('a call ended while its model is looked up leaves the chat\'s model '
        'as it is, ${named ? 'one it named' : 'the chat\'s own'}', () async {
      final chatId = await glazeChatOpenInApp(
        savedModels: [named ? 'harbor-model' : 'hidden-model'],
      );
      final app = runtime.container;
      final models = await readSettled(app, modelsProvider.future);
      app
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'harbor-model'));
      final calls = CallsService(
        app,
        events: events,
        turns: turns,
        ports: runtime.calls,
      );
      addTearDown(calls.dispose);
      // A model past the list is asked of the server, which holds its answer.
      final list = owui.holdModels = Completer<void>();
      owui.modelsAsked = Completer<void>();
      owui.models = const ['harbor-model', 'kiln-model', 'hidden-model'];
      final starting = calls.start(
        CallStart(chatId: chatId, model: named ? 'hidden-model' : null),
      );
      await owui.modelsAsked.future;
      expect(calls.get().phase, CallPhase.starting);
      await calls.end();
      list.complete();
      expect((await starting).phase, CallPhase.ended);
      expect(app.read(selectedModelProvider)?.id, 'harbor-model');
    });
  }

  test('a comparison in a window\'s chat whose own model is gone runs on the '
      'models chosen for it', () async {
    final chatId = await glazeChatOpenInApp(
      savedModels: [DirectModelId.encode('gone', 'sample')],
      answeredDirect: true,
    );
    runtime.container.read(activeConversationProvider.notifier).clear();
    final client = await windowClient();
    final accepted = SendTurnAccepted.fromJson(
      (await client.sendRequest(
            ConduitMethods.turnsSend,
            SendTurn(
              chatId: chatId,
              text: 'And then?',
              compareModels: const ['kiln-model', 'harbor-model'],
            ).toJson(),
          )
              as Map)
          .cast<String, dynamic>(),
    );
    expect(accepted.chatId, chatId);
    await hears(
      (e) =>
          e.event == ConduitEvents.turnStarted &&
          e.payload['messageId'] == accepted.assistantMessageId,
    );
    // This fake answers one model of a comparison: what is asked counts here.
    await owui.chats.admissionAsked.future;
    expect(
      [
        for (final column in owui.chats.completions.single['message_ids'] as List)
          (column as Map)['model_id'],
      ],
      ['kiln-model', 'harbor-model'],
    );
  });

  for (final what in ['call', 'message']) {
    test('a $what whose account changes as its model is looked up says so and '
        'leaves the selection as it is', () async {
      final chatId = await glazeChatOpenInApp(savedModels: ['harbor-model']);
      final app = runtime.container;
      final models = await readSettled(app, modelsProvider.future);
      final Future<Object?> asking = what == 'call'
          ? turns.holdForCall(chatId: chatId)
          : turns.send(SendTurn(chatId: chatId, text: 'And?', openChat: true));
      app.invalidate(openWebUiAuthSessionEpochProvider);
      final kiln = models.firstWhere((m) => m.id == 'kiln-model');
      app.read(selectedModelProvider.notifier).set(kiln);
      await check(asking).throws<RpcError>(
        (it) =>
            it.has((e) => e.code, 'code').equals(ConduitErrorCodes.sessionExpired),
      );
      expect(app.read(selectedModelProvider)?.id, 'kiln-model');
    });
  }

  group('composer.setTemporary', () {
    test('turns the app composer\'s switch on and off for its new chat', () {
      final app = runtime.container;

      turns.setTemporary(const ComposerTemporary(on: true));
      check(app.read(temporaryChatEnabledProvider)).isTrue();
      turns.setTemporary(const ComposerTemporary(on: false));
      check(app.read(temporaryChatEnabledProvider)).isFalse();
    });

    test('is refused, changing nothing, while the first message\'s chat is '
        'being made', () async {
      final app = runtime.container;
      // As the app keeps it from startup: its open chat follows the server's
      // id for a new chat.
      final remaps = app.listen(remapRouteSyncProvider, (_, _) {});
      addTearDown(remaps.close);
      final storedId = Completer<String>();
      final opened = app.listen<Conversation?>(activeConversationProvider, (
        _,
        next,
      ) {
        if (next != null && !next.id.startsWith('local:')) {
          if (!storedId.isCompleted) storedId.complete(next.id);
        }
      });
      addTearDown(opened.close);
      final made = owui.chats.holdNewChats = Completer<void>();
      owui.chats.newChatAsked = Completer<void>();
      addTearDown(() {
        if (!made.isCompleted) made.complete();
      });

      final sending = durableSend(app, 'A question for later', null);
      await owui.chats.newChatAsked.future;

      check(() => turns.setTemporary(const ComposerTemporary(on: true)))
          .throws<RpcError>()
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.conflict)
        ..has((e) => e.args['reason'], 'reason').equals('temporaryLocked');
      check(app.read(temporaryChatEnabledProvider)).isFalse();

      made.complete();
      await sending;
      await appIdle(await storedId.future);
    });

    test('switched once a message is sent, is for the next one', () async {
      final app = runtime.container;
      app.read(temporaryChatEnabledProvider.notifier).set(true);

      final sending = turns.send(
        const SendTurn(text: 'Which clay is safest?', openChat: true),
      );
      app.read(temporaryChatEnabledProvider.notifier).set(false);
      final accepted = await sending;

      check(isTemporaryChat(accepted.chatId)).isTrue();
      check(turns.appChatTemporary(accepted.chatId)).isTrue();
      final stored = await app
          .read(appDatabaseProvider)!
          .chatsDao
          .getChat(accepted.chatId);
      check(stored).isNull();
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
    });

    test('is refused on a host with no chat of its own', () {
      final daemon = TurnsService(runtime.container, events);
      addTearDown(daemon.dispose);

      check(() => daemon.setTemporary(const ComposerTemporary(on: true)))
          .throws<RpcError>()
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.unsupported);
      check(runtime.container.read(temporaryChatEnabledProvider)).isFalse();
    });
    test('is refused where the bar offers no switch: Save Chat stays for a '
        'temporary chat with messages, and a stored chat has none', () async {
      final app = runtime.container;
      final now = DateTime.utc(2026, 12, 12);
      app.read(temporaryChatEnabledProvider.notifier).set(true);
      app
          .read(activeConversationProvider.notifier)
          .set(
            Conversation(
              id: 'local:kiln-notes',
              title: 'Kiln notes',
              createdAt: now,
              updatedAt: now,
            ),
          );
      app.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
        ChatMessage(
          id: 'kiln-q',
          role: 'user',
          content: 'How hot is cone 6?',
          timestamp: now,
        ),
      ]);

      check(() => turns.setTemporary(const ComposerTemporary(on: false)))
          .throws<RpcError>()
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.conflict)
        ..has((e) => e.args['reason'], 'reason').equals('temporaryNotOffered');
      check(app.read(temporaryChatEnabledProvider)).isTrue();

      app.read(temporaryChatEnabledProvider.notifier).set(false);
      await glazeChatOpenInApp();
      check(() => turns.setTemporary(const ComposerTemporary(on: true)))
          .throws<RpcError>()
          .has((e) => e.args['reason'], 'reason')
          .equals('temporaryNotOffered');
      check(app.read(temporaryChatEnabledProvider)).isFalse();
    });

    test(
      'cannot turn temporary chat off where the server enforces it',
      () async {
        final app = runtime.container;
        owui.permissions = <String, dynamic>{
          'chat': <String, dynamic>{
            'temporary': true,
            'temporary_enforced': true,
          },
        };
        final enforced = Completer<void>();
        final watch = app.listen<bool>(temporaryChatEnforcedProvider, (
          _,
          next,
        ) {
          if (next && !enforced.isCompleted) enforced.complete();
        }, fireImmediately: true);
        addTearDown(watch.close);
        app.invalidate(userPermissionsProvider);
        await enforced.future;
        check(app.read(temporaryChatEnabledProvider)).isTrue();

        check(() => turns.setTemporary(const ComposerTemporary(on: false)))
            .throws<RpcError>()
            .has((e) => e.args['reason'], 'reason')
            .equals('temporaryNotOffered');
        check(app.read(temporaryChatEnabledProvider)).isTrue();
      },
    );
  });

  group('a follow-up', () {
    test('sent while the tray holds a file and a note takes neither, and '
        'leaves both for the next message', () async {
      final chatId = await glazeChatOpenInApp();
      final app = runtime.container;
      attachUploaded('kiln-log.pdf', 'file-kiln-log');
      app
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');

      final accepted = await turns.send(
        SendTurn(
          chatId: chatId,
          text: 'How thick should it be?',
          openChat: true,
          followUp: true,
        ),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      final sent = jsonEncode(owui.chats.completions.last);
      check(sent).contains('How thick should it be?');
      check(sent).not((it) => it.contains('note-glaze'));
      check(sent).not((it) => it.contains('file-kiln-log'));
      check(trayNames()).deepEquals(<String>['kiln-log.pdf']);
      check(app.read(contextAttachmentsProvider).map((a) => a.displayName))
          .deepEquals(<String>['Glaze notes']);
      check(trayLog).isEmpty();
    });

    test('goes only in the app\'s open chat, with no files or tray of its '
        'own', () async {
      final chatId = await glazeChatOpenInApp();
      final before = runtime.container.read(chatMessagesProvider).length;
      for (final request in <SendTurn>[
        SendTurn(chatId: chatId, text: 'And then?', followUp: true),
        SendTurn(
          chatId: chatId,
          text: 'And then?',
          openChat: true,
          followUp: true,
          shownTray: const <String>[],
        ),
        SendTurn(
          chatId: chatId,
          text: 'And then?',
          openChat: true,
          followUp: true,
          fileIds: const <String>['file-kiln-log'],
        ),
        SendTurn(
          chatId: chatId,
          text: 'And then?',
          openChat: true,
          followUp: true,
          compareModels: const <String>['harbor-model', 'kiln-model'],
        ),
      ]) {
        await refused(turns.send(request), ConduitErrorCodes.invalidParams);
      }
      check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    });

    test('goes to a model that takes no context, and the tray keeps the '
        'context it holds', () async {
      final app = runtime.container;
      final provider = await pickScriptedModel();
      app
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');

      final accepted = await turns.send(
        const SendTurn(text: 'And then?', openChat: true, followUp: true),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      check(provider.requests).length.equals(1);
      check(app.read(chatMessagesProvider).map((m) => m.content))
          .contains('And then?');
      check(app.read(contextAttachmentsProvider).map((a) => a.displayName))
          .deepEquals(<String>['Glaze notes']);
    });
  });

  // The chat gets its id with its answer not in the transcript: its rows are
  // cleared here as they show, so they are not stored with it either, and
  // the send finds its answer gone.
  for (final (said, leaves, renews) in [
    ('why', false, false),
    ('why, the account\'s session renewed meanwhile', false, true),
    ('the app opened another chat, once it has', true, false),
  ]) {
    test('a first message that fails before its answer shows says $said',
        () async {
      final app = runtime.container;
      await glazeChatOpenInApp();
      final other = app.read(activeConversationProvider)!;
      app.read(activeConversationProvider.notifier).clear();
      await pickScriptedModel();
      final clearing = app.listen<List<ChatMessage>>(chatMessagesProvider, (
        _,
        next,
      ) {
        if (next.isEmpty ||
            app.read(activeConversationProvider)?.id == other.id) {
          return;
        }
        app.read(chatMessagesProvider.notifier).clearMessages();
      });
      addTearDown(clearing.close);
      final made = <String>[];
      final opening = app.listen<Conversation?>(activeConversationProvider, (
        _,
        next,
      ) {
        if (next == null || next.id == other.id) return;
        made.add(next.id);
        if (leaves) {
          app.read(activeConversationProvider.notifier).set(other);
        }
        if (renews) {
          app.invalidate(openWebUiAuthSessionEpochProvider);
          app.read(openWebUiAuthSessionEpochProvider);
        }
      });
      addTearDown(opening.close);

      await check(
        turns.send(const SendTurn(text: 'And then?', openChat: true)),
      ).throws<RpcError>((it) {
        it
            .has((e) => e.code, 'code')
            .equals(
              leaves
                  ? ConduitErrorCodes.conflict
                  : ConduitErrorCodes.serverError,
            );
        it
            .has((e) => e.args['reason'], 'reason')
            .equals(leaves ? 'closed' : null);
        if (!leaves) {
          it
              .has((e) => e.args['detail'], 'detail')
              .equals('Direct conversation owner is no longer available.');
        }
      });
      check(made).length.equals(1);
      check(app.read(activeConversationProvider)?.id)
          .equals(leaves ? other.id : made.single);
    });
  }

  test('a comparison in the app\'s open chat that names the tray its page '
      'showed gives every model its file and context, which leave the '
      'tray', () async {
    final chatId = await glazeChatOpenInApp();
    final app = runtime.container;
    final uploaded = attachUploaded('kiln-log.pdf', 'file-kiln-log');
    app
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
    final note = app.read(contextAttachmentsProvider).single;
    // The tools the app's composer has chosen, which the request leaves out.
    app.read(selectedToolIdsProvider.notifier).set(<String>['tool-kiln']);

    final accepted = await turns.send(
      SendTurn(
        chatId: chatId,
        text: 'Which glaze, then?',
        openChat: true,
        compareModels: const <String>['harbor-model', 'kiln-model'],
        shownTray: <String>[
          composerTrayFileKey(uploaded),
          composerTrayContextKey(note),
        ],
      ),
    );
    // This fake stores one model's answer of a comparison, and its stored
    // copy replaces the transcript before the send returns: what both
    // answers are asked with is checked here, not how they stream. The send
    // can return with the request still in the outbox, for a later drain.
    await hears(
      (e) =>
          e.event == ConduitEvents.turnStarted &&
          e.payload['messageId'] == accepted.assistantMessageId,
    );
    await owui.chats.admissionAsked.future;
    await appIdle(chatId);

    final sent = owui.chats.completions.last;
    check(<Object?>[
      for (final target in sent['message_ids'] as List<Object?>)
        (target! as Map<String, dynamic>)['model_id'],
    ]).deepEquals(<String>['harbor-model', 'kiln-model']);
    check(jsonEncode(sent)).contains('file-kiln-log');
    check(jsonEncode(sent)).contains('note-glaze');
    check(sent['tool_ids'])
        .isA<List<Object?>>()
        .deepEquals(<String>['tool-kiln']);
    check(trayNames()).isEmpty();
    check(app.read(contextAttachmentsProvider)).isEmpty();
    check(trayLog).deepEquals(<String>[
      'take kiln-log.pdf',
      'retire kiln-log.pdf',
      'release kiln-log.pdf',
    ]);
    check(app.read(activeConversationProvider))
        .isA<Conversation>()
        .has((c) => c.id, 'id')
        .equals(chatId);
  });

  test('the context shown goes along to the model the message was sent to, '
      'though one that takes none is picked on its way', () async {
    final chatId = await glazeChatOpenInApp();
    final app = runtime.container;
    app
        .read(contextAttachmentsProvider.notifier)
        .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
    final note = app.read(contextAttachmentsProvider).single;
    final before = app.read(selectedModelProvider);
    addTearDown(() => app.read(selectedModelProvider.notifier).set(before));

    final sending = turns.send(
      SendTurn(
        chatId: chatId,
        text: 'Which glaze, then?',
        openChat: true,
        shownTray: <String>[composerTrayContextKey(note)],
      ),
    );
    app.read(selectedModelProvider.notifier).set(hermesSyntheticModel());
    await sending;

    final sent = jsonEncode(owui.chats.completions.last);
    check(sent).contains('harbor-model');
    check(sent).contains('note-glaze');
  });

  test('a comparison naming a tray of files read for Hermes is refused, '
      'writing nothing and keeping them', () async {
    final chatId = await glazeChatOpenInApp();
    final before = runtime.container.read(chatMessagesProvider).length;
    final held = attachUploaded(
      'kiln-log.pdf',
      'file-kiln-log',
      forHermes: true,
    );

    await refused(
      turns.send(
        SendTurn(
          chatId: chatId,
          text: 'Which glaze, then?',
          openChat: true,
          compareModels: const <String>['harbor-model', 'kiln-model'],
          shownTray: <String>[composerTrayFileKey(held)],
        ),
      ),
      ConduitErrorCodes.conflict,
      'hermesFiles',
    );

    check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    check(owui.chats.completions).isEmpty();
    check(trayNames()).deepEquals(<String>['kiln-log.pdf']);
    check(trayLog)
        .deepEquals(<String>['take kiln-log.pdf', 'release kiln-log.pdf']);
  });

  test('a comparison whose models cannot see the tray\'s picture is refused '
      'with the core\'s reason, writing nothing and keeping it', () async {
    final chatId = await glazeChatOpenInApp();
    final before = runtime.container.read(chatMessagesProvider).length;
    final picture = attachUploaded(
      'glaze.png',
      'data:image/png;base64,${base64Encode(utf8.encode('glaze'))}',
    );

    await check(
      turns.send(
        SendTurn(
          chatId: chatId,
          text: 'Which glaze is this?',
          openChat: true,
          compareModels: const <String>['harbor-model', 'kiln-model'],
          shownTray: <String>[composerTrayFileKey(picture)],
        ),
      ),
    ).throws<RpcError>(
      (it) => it
        ..has((e) => e.code, 'code').equals(ConduitErrorCodes.invalidParams)
        ..has((e) => e.args['reason'], 'reason').equals('visionUnsupported')
        ..has(
          (e) => e.args['models'],
          'models',
        ).equals('["harbor-model","kiln-model"]'),
    );

    check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    check(owui.chats.completions).isEmpty();
    check(trayNames()).deepEquals(<String>['glaze.png']);
    check(trayLog).deepEquals(<String>['take glaze.png', 'release glaze.png']);
  });

  test('a comparison retires what it stored once it is stored: its files and '
      'the context it took, not context added meanwhile', () async {
    final chatId = await glazeChatOpenInApp();
    final app = runtime.container;
    final uploaded = attachUploaded('kiln-log.pdf', 'file-kiln-log');
    final context = app.read(contextAttachmentsProvider.notifier)
      ..addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
    final note = app.read(contextAttachmentsProvider).single;
    // The person adds a note while the turn is being stored.
    final shown = app.listen<List<ChatMessage>>(chatMessagesProvider, (
      _,
      next,
    ) {
      if (next.any((m) => m.content == 'Which glaze, then?') &&
          app.read(contextAttachmentsProvider).length == 1) {
        context.addNote(noteId: 'note-kiln', displayName: 'Kiln notes');
      }
    });
    addTearDown(shown.close);
    // The stored turn's first drain waits.
    final drained = Completer<void>();
    final release = Completer<void>();
    drainGate = () {
      if (!drained.isCompleted) drained.complete();
      return release.future;
    };
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });

    final sending = turns.send(
      SendTurn(
        chatId: chatId,
        text: 'Which glaze, then?',
        openChat: true,
        compareModels: const <String>['harbor-model', 'kiln-model'],
        shownTray: <String>[
          composerTrayFileKey(uploaded),
          composerTrayContextKey(note),
        ],
      ),
    );
    await drained.future;

    check(trayNames()).isEmpty();
    check(trayLog)
        .deepEquals(<String>['take kiln-log.pdf', 'retire kiln-log.pdf']);
    check(app.read(contextAttachmentsProvider).map((a) => a.displayName))
        .deepEquals(<String>['Kiln notes']);

    release.complete();
    await sending;
    await appIdle(chatId);
    check(trayLog.last).equals('release kiln-log.pdf');
  });

  test('a refused comparison in the app\'s new chat leaves the app\'s model '
      'and its folder for the next chat as they were', () async {
    final app = runtime.container;
    final picture = attachUploaded(
      'glaze.png',
      'data:image/png;base64,${base64Encode(utf8.encode('glaze'))}',
    );

    await refused(
      turns.send(
        SendTurn(
          text: 'Which glaze is this?',
          openChat: true,
          folderId: 'folder-kiln',
          model: 'kiln-model',
          compareModels: const <String>['kiln-model', 'harbor-model'],
          shownTray: <String>[composerTrayFileKey(picture)],
        ),
      ),
      ConduitErrorCodes.invalidParams,
      'visionUnsupported',
    );

    check(app.read(selectedModelProvider)?.id).equals('harbor-model');
    check(app.read(isManualModelSelectionProvider)).isFalse();
    check(app.read(pendingFolderIdProvider)).isNull();
    check(trayNames()).deepEquals(<String>['glaze.png']);
  });

  test('a comparison stored in the app\'s new chat keeps the folder the app '
      'chose next, though the app leaves the chat before its first drain '
      'ends', () async {
    final app = runtime.container;
    // As the app keeps it from startup: its open chat follows the server's
    // id for a new chat.
    final remaps = app.listen(remapRouteSyncProvider, (_, _) {});
    addTearDown(remaps.close);
    final drained = Completer<void>();
    final release = Completer<void>();
    drainGate = () {
      if (!drained.isCompleted) drained.complete();
      return release.future;
    };
    addTearDown(() {
      if (!release.isCompleted) release.complete();
    });

    final sending = turns.send(
      const SendTurn(
        text: 'Which glaze, then?',
        openChat: true,
        folderId: 'folder-kiln',
        compareModels: <String>['harbor-model', 'kiln-model'],
      ),
    );
    await drained.future;
    // Stored: the app shows the turn's chat. Then New Chat in the same
    // folder.
    final turnChat = app.read(activeConversationProvider)!.id;
    app.read(activeConversationProvider.notifier).clear();
    app.read(pendingFolderIdProvider.notifier).set('folder-kiln');

    await refused(sending, ConduitErrorCodes.conflict, 'closed');
    check(app.read(pendingFolderIdProvider)).equals('folder-kiln');

    // The old send's turn goes on in the background once its drain is
    // released: its chat is stored on the server, then its answer is asked
    // for. Both are listened for before the release.
    final stored = app
        .read(syncEngineProvider.notifier)
        .remapEvents
        .firstWhere((e) => e.entityKind == 'chat' && e.fromId == turnChat);
    release.complete();
    await stored;
    await owui.chats.taskStarted.future;
    check(app.read(pendingFolderIdProvider)).equals('folder-kiln');
  });

  test('a comparison stored in the app\'s new chat never puts back its folder, '
      'though retiring its tray throws', () async {
    final app = runtime.container;
    final remaps = app.listen(remapRouteSyncProvider, (_, _) {});
    addTearDown(remaps.close);
    final uploaded = attachUploaded('kiln-log.pdf', 'file-kiln-log');
    // As the turn is stored, the app goes to New Chat in the same folder,
    // and retiring the tray's files fails.
    onRetire = () {
      app.read(pendingFolderIdProvider.notifier).set('folder-kiln');
      throw StateError('the files could not be retired');
    };

    // Stored, the send may be answered either way; the folder is the
    // app's.
    await turns
        .send(
          SendTurn(
            text: 'Which glaze, then?',
            openChat: true,
            folderId: 'folder-kiln',
            compareModels: const <String>['harbor-model', 'kiln-model'],
            shownTray: <String>[composerTrayFileKey(uploaded)],
          ),
        )
        .then<Object?>((accepted) => accepted, onError: (Object _) => null);

    check(app.read(pendingFolderIdProvider)).equals('folder-kiln');
    final idle = Completer<void>();
    final answering = app.listen<Set<String>>(activeChatIdsProvider, (_, next) {
      if (next.isEmpty && !idle.isCompleted) idle.complete();
    }, fireImmediately: true);
    addTearDown(answering.close);
    await idle.future;
  });

  test('a refused comparison leaves the folder a newer draft chose, though it '
      'is the same folder', () async {
    final app = runtime.container;
    final picture = attachUploaded(
      'glaze.png',
      'data:image/png;base64,${base64Encode(utf8.encode('glaze'))}',
    );
    // While the send waits, the person starts New Chat and picks the same
    // folder again.
    var chosen = false;
    final folder = app.listen<String?>(pendingFolderIdProvider, (_, next) {
      if (next != 'folder-kiln' || chosen) return;
      chosen = true;
      scheduleMicrotask(() {
        app.read(pendingFolderIdProvider.notifier)
          ..clear()
          ..set('folder-kiln');
      });
    });
    addTearDown(folder.close);

    await refused(
      turns.send(
        SendTurn(
          text: 'Which glaze is this?',
          openChat: true,
          folderId: 'folder-kiln',
          compareModels: const <String>['kiln-model', 'harbor-model'],
          shownTray: <String>[composerTrayFileKey(picture)],
        ),
      ),
      ConduitErrorCodes.invalidParams,
      'visionUnsupported',
    );

    check(chosen).isTrue();
    check(app.read(pendingFolderIdProvider)).equals('folder-kiln');
  });

  test(
    'a comparison refused for a temporary chat says so as the core does',
    () async {
      final app = runtime.container;
      app.read(temporaryChatEnabledProvider.notifier).set(true);

      await refused(
        turns.send(
          const SendTurn(
            text: 'Which glaze, then?',
            openChat: true,
            compareModels: <String>['harbor-model', 'kiln-model'],
          ),
        ),
        ConduitErrorCodes.invalidParams,
        'unavailable',
      );
      check(app.read(chatMessagesProvider)).isEmpty();
    },
  );

  test('a send naming the tray retires the context it stored, not context '
      'added while it was being stored', () async {
    final chatId = await glazeChatOpenInApp();
    final app = runtime.container;
    final context = app.read(contextAttachmentsProvider.notifier)
      ..addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
    // The person adds a note once the message shows, before it is stored.
    final shown = app.listen<List<ChatMessage>>(chatMessagesProvider, (
      _,
      next,
    ) {
      if (next.any((m) => m.content == 'How thick should it be?') &&
          app.read(contextAttachmentsProvider).length == 1) {
        context.addNote(noteId: 'note-kiln', displayName: 'Kiln notes');
      }
    });
    addTearDown(shown.close);

    final accepted = await turns.send(
      SendTurn(
        chatId: chatId,
        text: 'How thick should it be?',
        openChat: true,
        shownTray: <String>[
          composerTrayContextKey(app.read(contextAttachmentsProvider).single),
        ],
      ),
    );
    await hears(
      (e) =>
          e.event == ConduitEvents.turnFinished &&
          e.payload['messageId'] == accepted.assistantMessageId,
    );
    await appIdle(chatId);

    check(jsonEncode(owui.chats.completions.last)).contains('note-glaze');
    check(app.read(contextAttachmentsProvider).map((a) => a.displayName))
        .deepEquals(<String>['Kiln notes']);
  });

  group('a comparison\'s own controls in the app\'s open chat', () {
    test('Stop This Response stops that answer\'s task alone', () async {
      final chatId = await glazeChatOpenInApp();
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      final stream = owui.chats.holdStream = Completer<void>();
      addTearDown(() {
        if (!stream.isCompleted) stream.complete();
      });
      final answers = await durableCompareSend(
        runtime.container,
        'Which glaze, then?',
        null,
        models: [
          for (final id in const <String>['harbor-model', 'kiln-model'])
            models.firstWhere((m) => m.id == id),
        ],
      );
      final first = answers.first.assistantMessageId;
      // Its task is the app's to stop once the server has named it.
      final bound = Completer<void>();
      final watch = runtime.container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, next) {
          final task = next
              .where((m) => m.id == first)
              .firstOrNull
              ?.metadata?['taskId'];
          if ('${task ?? ''}'.isNotEmpty && !bound.isCompleted) {
            bound.complete();
          }
        },
        fireImmediately: true,
      );
      await bound.future;
      watch.close();

      check(await turns.stopAnswer(chatId, first)).isTrue();
      check(owui.chats.stopped).length.equals(1);
      await appIdle(chatId);
    });

    test(
      'Merge Responses runs in the app\'s chat and streams to the window',
      () async {
        const chatId = 'chat-drawer';
        owui.chats.seed(chatId, userId: 'user-ada', title: 'Drawers');
        Map<String, dynamic> answer(String id, int slot, String model) =>
            <String, dynamic>{
              'id': id,
              'parentId': 'drawer-q',
              'childrenIds': <String>[],
              'role': 'assistant',
              'content': 'The $model drawer.',
              'model': model,
              'modelIdx': slot,
              'done': true,
              'timestamp': 1764000001,
            };
        (owui.chats.stored[chatId]!['chat'] as Map<String, dynamic>)
          ..['models'] = <String>['harbor-model', 'kiln-model']
          ..['history'] = <String, dynamic>{
            'currentId': 'drawer-a',
            'messages': <String, dynamic>{
              'drawer-q': <String, dynamic>{
                'id': 'drawer-q',
                'parentId': null,
                'childrenIds': <String>['drawer-a', 'drawer-b'],
                'role': 'user',
                'content': 'Which drawer?',
                'models': <String>['harbor-model', 'kiln-model'],
                'timestamp': 1764000000,
              },
              'drawer-a': answer('drawer-a', 0, 'harbor-model'),
              'drawer-b': answer('drawer-b', 1, 'kiln-model'),
            },
          };
        final sync = runtime.container.read(syncEngineProvider.notifier);
        await sync.pullChatNow(chatId);
        runtime.container
            .read(activeConversationProvider.notifier)
            .set(
              await readSettled(
                runtime.container,
                loadConversationProvider(chatId).future,
              ),
            );
        subscribeWindow(events, turns, 'window', <String>[chatId]);
        owui.chats.answer = 'Either drawer.';

        final started = await turns.merge(
          const MergeTurn(
            chatId: chatId,
            messageId: 'drawer-a',
            targetId: 'drawer-b',
            sourceIds: <String>['drawer-a', 'drawer-b'],
          ),
        );
        check(started.targetId).equals('drawer-b');
        final ended = MergeProgress.fromJson(
          (await hears(
            (e) =>
                e.event == ConduitEvents.messagesMerge &&
                e.payload['running'] == false,
          )).payload,
        );
        check(ended.error).isNull();
        check(ended.text).equals('Either drawer.');
        // On the column shown, in the transcript the app itself shows.
        final shown = runtime.container
            .read(chatMessagesProvider)
            .singleWhere((m) => m.id == 'drawer-a');
        check(
          ChatMergedResponse.tryFrom(
            shown.versions.singleWhere((v) => v.id == 'drawer-b').merged,
          )?.content,
        ).equals('Either drawer.');
        await sync.pullChatNow(chatId);
      },
    );
  });
}
