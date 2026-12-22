@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        chatSessionRegistryProvider,
        continueOpenWebUiAnswer,
        durableCompareSend,
        durableSend,
        pendingOpenWebUiChatSettingsProvider,
        webSearchEnabledProvider;
import 'package:conduit_core/features/chat/models/chat_context_attachment.dart';
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart'
    show contextAttachmentsProvider;
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueProvider;
import 'package:conduit_core/features/direct_connections/providers/direct_connection_providers.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart'
    show markHermesFile;
import 'package:conduit_core/features/hermes/services/hermes_session_provenance.dart'
    show kHermesSessionConversationIdPrefix, markNativeHermesConversation;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        ActiveConversationRemapNamespace,
        activeChatIdsProvider,
        activeConversationInPlaceRemapProvider,
        activeConversationProvider,
        isManualModelSelectionProvider,
        loadConversationProvider,
        modelsProvider,
        pendingFolderIdProvider,
        selectedModelProvider,
        temporaryChatEnabledProvider;
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedToolIdsProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:checks/checks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart' show Ref;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// The chat the phone app has open, served over the protocol from the app's
/// own state: a turn started anywhere in the app streams to a window that
/// shows it, a window's own turn runs in the app's chat, and opening
/// another chat or changing the account ends what the windows are sent.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late EventBus events;
  late TurnsService turns;
  late String model;
  late List<EventEnvelope> heard;
  late List<(bool Function(EventEnvelope), Completer<EventEnvelope>)> waiting;

  /// What each send did with the app composer's tray through the core's
  /// port, by file name: as the app's upload controller stands behind it.
  late List<String> trayLog;

  /// Runs before every outbox drain while set: a test makes the drain after
  /// a message is stored fail.
  Future<void> Function()? drainGate;

  ComposerTraySend Function() traySend(Ref ref) => () {
    final files = <FileUploadState>[
      for (final file in ref.read(attachedFilesProvider))
        if (isSendableTrayFile(file)) file,
    ];
    final names = files.map((f) => f.fileName).join(',');
    trayLog.add('take $names'.trim());
    return (
      files: files,
      retire: () async {
        trayLog.add('retire $names'.trim());
        ref.read(attachedFilesProvider.notifier).releaseIdentical(files);
      },
      release: () async => trayLog.add('release $names'.trim()),
    );
  };

  /// The model the app's composer sends with, picked by hand.
  Future<void> pickInApp() async {
    final discovered = await readSettled(
      runtime.container,
      directModelDiscoveryProvider.future,
    );
    final picked = discovered.models.firstWhere((m) => m.id == model);
    runtime.container.read(isManualModelSelectionProvider.notifier).set(true);
    runtime.container
        .read(selectedModelProvider.notifier)
        .set(picked, allowHidden: true);
  }

  setUp(() async {
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    temporary = Directory.systemTemp.createTempSync('turns-open-chat');
    addTearDown(() => temporary.deleteSync(recursive: true));
    trayLog = <String>[];
    drainGate = null;
    runtime = await startTestCore(
      temporary,
      outboxDrainGate: () async => drainGate?.call(),
      overrides: [composerTraySendProvider.overrideWith(traySend)],
    );
    addTearDown(runtime.dispose);
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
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
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    await pickInApp();
  });

  /// The first event the window heard, or hears next, that [test] takes.
  Future<EventEnvelope> hears(bool Function(EventEnvelope) test) {
    final already = heard.where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final done = Completer<EventEnvelope>();
    waiting.add((test, done));
    return done.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => throw StateError(
        'not heard; heard: ${[for (final e in heard) e.event]}',
      ),
    );
  }

  bool Function(EventEnvelope) event(String name, {String? text}) =>
      (e) =>
          e.event == name &&
          (text == null || '${e.payload['text']}'.trim() == text);

  Conversation? openInApp() =>
      runtime.container.read(activeConversationProvider);

  /// What the app's composer does: a message sent in the chat it has open.
  Future<void> sendInApp(String text) =>
      durableSend(runtime.container, text, null);

  /// A chat the app has open, with one answer in it.
  Future<String> chatOpenInApp(String text) async {
    await sendInApp(text);
    return openInApp()!.id;
  }

  void show(List<String> chats) =>
      subscribeWindow(events, turns, 'window', chats);

  /// A picture attached in the app's composer, its upload finished (a
  /// Direct image, as the app prepares one) unless [uploaded] is false.
  FileUploadState attach(
    String name, {
    bool uploaded = true,
    bool forHermes = false,
  }) {
    final file = File('${temporary.path}/$name')
      ..writeAsBytesSync(utf8.encode(name));
    final tray = runtime.container.read(attachedFilesProvider.notifier)
      ..addFiles([LocalAttachment(file: file, displayName: name)]);
    if (!uploaded) return runtime.container.read(attachedFilesProvider).last;
    final dataUrl = 'data:image/png;base64,${base64Encode(utf8.encode(name))}';
    var done = FileUploadState(
      file: file,
      fileName: name,
      fileSize: name.length,
      progress: 1,
      status: FileUploadStatus.completed,
      fileId: dataUrl,
      isImage: true,
      base64DataUrl: dataUrl,
    );
    if (forHermes) done = markHermesFile(done);
    tray.updateFileState(file.path, done);
    return done;
  }

  List<String> trayNames() => <String>[
    for (final file in runtime.container.read(attachedFilesProvider))
      file.fileName,
  ];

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

  List<String> heardFor(String messageId) => <String>[
    for (final e in heard)
      if (e.payload['messageId'] == messageId) e.event,
  ];

  /// A native page's connection to this host, handshaken, its chats
  /// answered by [chats].
  Future<json_rpc.Peer> rpcClient(ChatsService chats) async {
    final pipe = StreamChannelController<String>(sync: true);
    final session = RpcSession(
      sessionId: 'page',
      channel: pipe.local,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'ios',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here stops the host'),
      ),
      events: events,
      services: () => CoreServices(turns: turns, chats: chats),
    );
    unawaited(session.listen());
    final client = json_rpc.Peer(pipe.foreign);
    unawaited(client.listen());
    addTearDown(() async {
      await client.close();
      await session.close();
    });
    await client.sendRequest(
      ConduitMethods.systemHandshake,
      const HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ).toJson(),
    );
    return client;
  }

  group('Direct', () {
    setUp(() async {
      await DirectService(runtime.container).setHistory(localOnly: true);
    });

    test('a turn the app starts in its open chat streams to a window that '
        'shows it', () async {
      final chatId = await chatOpenInApp('first');
      show(<String>[chatId]);

      final running = sendInApp('hold:app Words from the app');
      final delta = await hears(
        event(ConduitEvents.turnDelta, text: 'Words from the app'),
      );
      final messageId = '${delta.payload['messageId']}';
      // A page's send while it runs is refused, saying a reply runs.
      await expectLater(
        turns.send(SendTurn(chatId: chatId, text: 'Next', openChat: true)),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'generating'),
        ),
      );
      provider.release('app');
      await running;
      final completed = TurnCompleted.fromJson(
        (await hears(event(ConduitEvents.turnCompleted))).payload,
      );

      expect(completed.chatId, chatId);
      expect(completed.messageId, messageId);
      expect(completed.text.trim(), 'Words from the app');
      final told = heardFor(messageId);
      expect(told.first, ConduitEvents.turnStarted);
      expect(told, contains(ConduitEvents.turnBlocks));
      expect(told.sublist(told.length - 2), <String>[
        ConduitEvents.turnCompleted,
        ConduitEvents.turnFinished,
      ]);
      // Followed in the app's chat: no copy of it anywhere.
      expect(
        runtime.container.read(chatSessionRegistryProvider).scopes,
        isEmpty,
      );
    });

    test('a window\'s send in the open chat runs in the app\'s chat, opening '
        'no scope of its own', () async {
      final chatId = await chatOpenInApp('first');

      // Before any window shows it: the request alone finds the app's chat.
      final accepted = await turns.send(
        SendTurn(chatId: chatId, model: model, text: 'hold:win From the page'),
      );
      expect(accepted.chatId, chatId);
      expect(
        runtime.container.read(chatSessionRegistryProvider).scopes,
        isEmpty,
      );
      show(<String>[chatId]);
      await hears(event(ConduitEvents.turnDelta, text: 'From the page'));
      // The app's own transcript is the one answering.
      final answer = runtime.container
          .read(chatMessagesProvider)
          .where((m) => m.id == accepted.assistantMessageId)
          .single;
      expect(answer.isStreaming, isTrue);
      // `chats.get` reads that live transcript: the answer still streaming.
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      final live = (await chats.get(chatId))!.messages.last;
      expect(live.id, accepted.assistantMessageId);
      expect(live.streaming, isTrue);

      provider.release('win');
      final completed = TurnCompleted.fromJson(
        (await hears(event(ConduitEvents.turnCompleted))).payload,
      );
      expect(completed.messageId, accepted.assistantMessageId);
      expect(openInApp()!.id, chatId);
    });

    test('a page\'s send in the open chat runs on the chat\'s own model, not '
        'on a default the app selected since', () async {
      final chatId = await chatOpenInApp('first');
      show(<String>[chatId]);
      final app = runtime.container;
      app.read(isManualModelSelectionProvider.notifier).set(false);
      app
          .read(selectedModelProvider.notifier)
          .set(const Model(id: 'account-default', name: 'Default'));

      final accepted = await turns.send(
        SendTurn(chatId: chatId, text: 'Second', openChat: true),
      );
      await hears(event(ConduitEvents.turnCompleted));

      final answer = app
          .read(chatMessagesProvider)
          .singleWhere((m) => m.id == accepted.assistantMessageId);
      expect(answer.model, model);
      expect(app.read(selectedModelProvider)?.id, model);
      expect(app.read(isManualModelSelectionProvider), isFalse);
    });

    test('a window\'s send in the app\'s new chat makes the chat in the '
        'app', () async {
      expect(openInApp(), isNull);
      expect(
        turns.openChat().chatId,
        isNull,
        reason: 'the app shows a new chat',
      );

      final accepted = await turns.send(
        SendTurn(model: model, text: 'Hello there', openChat: true),
      );

      expect(openInApp()?.id, accepted.chatId);
      expect(
        runtime.container.read(chatSessionRegistryProvider).scopes,
        isEmpty,
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.chatsOpenChanged &&
            e.payload['chatId'] == accepted.chatId,
      );
    });

    test('a send for the app\'s new chat is refused once the app has opened '
        'another, and goes nowhere', () async {
      final other = await chatOpenInApp('another chat');
      final otherChat = openInApp()!;
      final transcript = runtime.container.read(chatMessagesProvider);
      runtime.container.read(activeConversationProvider.notifier).clear();
      final asked = provider.requests.length;

      // Checked as it is asked; the app opens the other chat while the send
      // waits for its model.
      final sending = turns.send(
        SendTurn(model: model, text: 'Meant for the new chat', openChat: true),
      );
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(otherChat);

      await expectLater(
        sending,
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.conflict,
          ),
        ),
      );
      expect(openInApp()!.id, other);
      expect(runtime.container.read(chatMessagesProvider), transcript);
      expect(provider.requests, hasLength(asked));
    });

    test('a send making the app\'s new chat never takes another chat the '
        'app opens meanwhile', () async {
      // Another chat, its answer still being written.
      final runningOther = sendInApp('hold:other Words in the other chat');
      final writing = Completer<void>();
      final watch = runtime.container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, next) {
          final last = next.lastOrNull;
          if (last != null &&
              last.role == 'assistant' &&
              last.isStreaming &&
              !writing.isCompleted) {
            writing.complete();
          }
        },
      );
      await writing.future;
      watch.close();
      final opened = Completer<Conversation>();
      final opening = runtime.container.listen<Conversation?>(
        activeConversationProvider,
        (_, next) {
          if (next != null && !opened.isCompleted) opened.complete(next);
        },
        fireImmediately: true,
      );
      final otherChat = await opened.future;
      opening.close();
      runtime.container.read(activeConversationProvider.notifier).clear();

      // The app opens the other chat once the send has its turn waiting,
      // before the send has made its chat: two turns of the event loop after
      // the send picks its model (named in the request, so a pick by hand).
      runtime.container
          .read(isManualModelSelectionProvider.notifier)
          .set(false);
      final toggled = runtime.container.listen<bool>(
        isManualModelSelectionProvider,
        (_, _) {
          scheduleMicrotask(
            () => scheduleMicrotask(
              () => runtime.container
                  .read(activeConversationProvider.notifier)
                  .set(otherChat),
            ),
          );
        },
      );
      final asked = provider.requests.length;
      await expectLater(
        turns.send(
          SendTurn(
            model: model,
            text: 'Meant for a new chat',
            openChat: true,
            webSearch: true,
          ),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'closed'),
        ),
      );
      toggled.close();

      expect(openInApp()!.id, otherChat.id);
      expect(provider.requests, hasLength(asked));
      expect(
        heard.where(
          (e) =>
              e.payload['chatId'] == otherChat.id &&
              e.event == ConduitEvents.turnStarted,
        ),
        isEmpty,
      );
      provider.release('other');
      await runningOther;
    });

    test('a send that made no chat leaves nothing behind: the chat the app '
        'opened takes the next send', () async {
      final otherId = await chatOpenInApp('another chat');
      final otherChat = openInApp()!;
      runtime.container.read(activeConversationProvider.notifier).clear();

      // The app opens the other chat once the send has its turn waiting,
      // before the send has made its chat (as in the test above); the
      // send then fails.
      runtime.container
          .read(isManualModelSelectionProvider.notifier)
          .set(false);
      final toggled = runtime.container.listen<bool>(
        isManualModelSelectionProvider,
        (_, _) {
          scheduleMicrotask(
            () => scheduleMicrotask(
              () => runtime.container
                  .read(activeConversationProvider.notifier)
                  .set(otherChat),
            ),
          );
        },
      );
      await expectLater(
        turns.send(
          SendTurn(
            model: model,
            text: 'Meant for a new chat',
            openChat: true,
            webSearch: true,
          ),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'closed'),
        ),
      );
      toggled.close();
      expect(openInApp()!.id, otherId);

      final next = await turns.send(
        SendTurn(chatId: otherId, model: model, text: 'Now for this'),
      );
      expect(next.chatId, otherId);
    });

    test('a window that shows a chat the app opens again hears the app\'s '
        'next answer there', () async {
      final chatId = await chatOpenInApp('first');
      final chat = openInApp()!;
      show(<String>[chatId]);
      runtime.container.read(activeConversationProvider.notifier).clear();
      await chatOpenInApp('another chat');

      // The app opens the chat again; the window never stopped showing it.
      runtime.container.read(activeConversationProvider.notifier).set(chat);
      final running = sendInApp('hold:again Words again');

      await hears(event(ConduitEvents.turnDelta, text: 'Words again'));
      provider.release('again');
      await running;
      await hears(
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['chatId'] == chatId,
      );
    });

    test('a window\'s second send is refused while a scope still answers in '
        'a chat the app has since opened', () async {
      final chatId = await chatOpenInApp('first');
      final chat = openInApp()!;
      runtime.container.read(activeConversationProvider.notifier).clear();
      await chatOpenInApp('another chat');
      final other = openInApp()!;
      show(<String>[chatId]);

      // Not the app's open chat: told by a scope of its own.
      final first = await turns.send(
        SendTurn(chatId: chatId, model: model, text: 'hold:scope Told here'),
      );
      await hears(event(ConduitEvents.turnDelta, text: 'Told here'));
      runtime.container.read(activeConversationProvider.notifier).set(chat);
      final asked = provider.requests.length;

      await expectLater(
        turns.send(
          SendTurn(chatId: chatId, model: model, text: 'A second question'),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.conflict,
          ),
        ),
      );
      expect(provider.requests, hasLength(asked));

      // Asked for as the app's open chat, the same: never started in the
      // scope, and not in the app's chat while the scope answers.
      await expectLater(
        turns.send(
          SendTurn(
            chatId: chatId,
            model: model,
            text: 'Asked as the open chat',
            openChat: true,
          ),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'generating'),
        ),
      );
      expect(provider.requests, hasLength(asked));

      // A send for the app's open chat, which the app leaves while the send
      // waits for its model: the chat is no longer the one it was asked for,
      // whatever still answers there.
      final left = turns.send(
        SendTurn(
          chatId: chatId,
          model: model,
          text: 'A third question',
          openChat: true,
        ),
      );
      runtime.container.read(activeConversationProvider.notifier).set(other);
      await expectLater(
        left,
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'closed'),
        ),
      );
      expect(provider.requests, hasLength(asked));

      provider.release('scope');
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == first.assistantMessageId,
      );
      await turns.settled(chatId);
    });

    test('a window\'s Regenerate in the app\'s open chat leaves what is '
        'attached to the app\'s next message alone', () async {
      final chatId = await chatOpenInApp('first');
      final answerId = runtime.container.read(chatMessagesProvider).last.id;
      show(<String>[chatId]);
      // Attached in the app's composer, for a message not yet sent.
      runtime.container
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-tides', displayName: 'Tide notes');

      final accepted = await turns.regenerate(
        RegenerateTurn(chatId: chatId, messageId: answerId, model: model),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );

      expect(
        runtime.container
            .read(contextAttachmentsProvider)
            .map((a) => a.displayName),
        <String>['Tide notes'],
      );
    });

    test('a send in the app\'s open chat is refused while the app\'s '
        'composer holds context for its next message, which stays', () async {
      final chatId = await chatOpenInApp('first');
      final before = runtime.container.read(chatMessagesProvider).length;
      runtime.container
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-reef', displayName: 'Reef notes');

      await expectLater(
        turns.send(
          SendTurn(chatId: chatId, text: 'From the page', openChat: true),
        ),
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.conflict)
              .having((e) => e.args['reason'], 'reason', 'composerHolds'),
        ),
      );

      expect(
        runtime.container
            .read(contextAttachmentsProvider)
            .map((a) => a.displayName),
        <String>['Reef notes'],
      );
      expect(runtime.container.read(chatMessagesProvider).length, before);
    });

    test('a send in the app\'s open chat that names the tray its page showed '
        'sending takes exactly those files, retires them once admitted, and '
        'leaves a file still uploading', () async {
      final chatId = await chatOpenInApp('first');
      final harbor = attach('harbor.png');
      attach('kiln.png', uploaded: false);
      show(<String>[chatId]);

      final accepted = await turns.send(
        SendTurn(
          chatId: chatId,
          text: 'Which is older?',
          openChat: true,
          shownTray: <String>[composerTrayFileKey(harbor)],
        ),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await turns.settled(chatId);

      final question = provider.requests.last.lastWhere(
        (m) => m['role'] == 'user',
      );
      check(jsonEncode(question['content'])).contains(harbor.fileId!);
      check(trayNames()).deepEquals(<String>['kiln.png']);
      check(trayLog).deepEquals(<String>[
        'take harbor.png',
        'retire harbor.png',
        'release harbor.png',
      ]);
    });

    test('a send naming the tray its page showed is refused, taking nothing, '
        'while the tray differs from what was shown', () async {
      final chatId = await chatOpenInApp('first');
      final before = runtime.container.read(chatMessagesProvider).length;
      final harbor = attach('harbor.png');
      final kiln = attach('kiln.png', uploaded: false);
      final gone = composerTrayFileKey(attach('reef.png'));
      runtime.container
          .read(attachedFilesProvider.notifier)
          .removeFile('${temporary.path}/reef.png');
      Future<SendTurnAccepted> send(List<String> shown) => turns.send(
        SendTurn(
          chatId: chatId,
          text: 'Which is older?',
          openChat: true,
          shownTray: shown,
        ),
      );

      // A file the page showed has left the tray.
      await refused(
        send(<String>[composerTrayFileKey(harbor), gone]),
        ConduitErrorCodes.conflict,
        'trayChanged',
      );
      // A file ready to send that the page did not show.
      await refused(
        send(const <String>[]),
        ConduitErrorCodes.conflict,
        'trayChanged',
      );
      // A file the page showed has not finished uploading.
      await refused(
        send(<String>[composerTrayFileKey(harbor), composerTrayFileKey(kiln)]),
        ConduitErrorCodes.conflict,
        'trayNotReady',
      );

      check(trayNames()).deepEquals(<String>['harbor.png', 'kiln.png']);
      check(trayLog).isEmpty();
      check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    });

    test('a send naming the tray its page showed lets its files go untaken '
        'when it is refused once it holds them', () async {
      final chatId = await chatOpenInApp('first');
      final before = runtime.container.read(chatMessagesProvider).length;
      final context = runtime.container.read(
        contextAttachmentsProvider.notifier,
      )..addNote(noteId: 'note-reef', displayName: 'Reef notes');

      final note = composerTrayContextKey(
        runtime.container.read(contextAttachmentsProvider).single,
      );
      // Context alone is no message.
      await refused(
        turns.send(
          SendTurn(
            chatId: chatId,
            text: ' ',
            openChat: true,
            shownTray: <String>[note],
          ),
        ),
        ConduitErrorCodes.invalidParams,
      );
      // A Direct connection on the device takes no context, as the app's
      // own send refuses it: said before anything is written.
      await refused(
        turns.send(
          SendTurn(
            chatId: chatId,
            text: 'Summarise this',
            openChat: true,
            shownTray: <String>[note],
          ),
        ),
        ConduitErrorCodes.unsupported,
        'contextNotOffered',
      );
      check(trayLog).deepEquals(<String>['take', 'release', 'take', 'release']);
      check(runtime.container.read(contextAttachmentsProvider)).length
          .equals(1);
      check(runtime.container.read(chatMessagesProvider)).length.equals(before);
      context.clear();
      trayLog.clear();

      // Read for a Hermes agent: it goes to Hermes or nowhere.
      final agentFile = attach('log.png', forHermes: true);
      await refused(
        turns.send(
          SendTurn(
            chatId: chatId,
            text: 'Summarise this',
            openChat: true,
            shownTray: <String>[composerTrayFileKey(agentFile)],
          ),
        ),
        ConduitErrorCodes.conflict,
        'hermesFiles',
      );

      check(trayNames()).deepEquals(<String>['log.png']);
      check(trayLog).deepEquals(<String>['take log.png', 'release log.png']);
      check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    });

    test('a send whose page showed no context is refused before anything is '
        'written when context is attached before the send takes it', () async {
      final chatId = await chatOpenInApp('first');
      final app = runtime.container;
      final before = app.read(chatMessagesProvider).length;
      final asked = provider.requests.length;
      // Attached between the tray's check and the core taking the context:
      // as the model the request names is picked.
      app.read(isManualModelSelectionProvider.notifier).set(false);
      var attached = false;
      final picked = app.listen<bool>(isManualModelSelectionProvider, (_, _) {
        if (attached) return;
        attached = true;
        app
            .read(contextAttachmentsProvider.notifier)
            .addNote(noteId: 'note-reef', displayName: 'Reef notes');
      });
      addTearDown(picked.close);

      await check(
        turns.send(
          SendTurn(
            chatId: chatId,
            model: model,
            text: 'Summarise this',
            openChat: true,
            shownTray: const <String>[],
          ),
        ),
      ).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(ConduitErrorCodes.unsupported)
          ..has((e) => e.args['reason'], 'reason').equals('contextNotOffered'),
      );

      check(attached).isTrue();
      check(app.read(chatMessagesProvider)).length.equals(before);
      check(provider.requests).length.equals(asked);
      check(app.read(contextAttachmentsProvider).map((c) => c.displayName))
          .deepEquals(<String>['Reef notes']);
      check(trayLog).deepEquals(<String>['take', 'release']);
    });

    test('a send naming the tray its page showed that is refused once it '
        'holds the tray leaves what the new chat was to be made with as it '
        'was', () async {
      final app = runtime.container;
      final folderBefore = app.read(pendingFolderIdProvider);
      final settingsBefore = app.read(pendingOpenWebUiChatSettingsProvider);
      // Read for a Hermes agent: the core refuses it for this model.
      final agentFile = attach('log.png', forHermes: true);

      await check(
        turns.send(
          SendTurn(
            text: 'Summarise this',
            openChat: true,
            folderId: 'folder-kiln',
            chatParams: const <String, dynamic>{'system': 'Answer briefly'},
            shownTray: <String>[composerTrayFileKey(agentFile)],
          ),
        ),
      ).throws<RpcError>(
        (it) => it.has((e) => e.args['reason'], 'reason').equals('hermesFiles'),
      );

      check(app.read(pendingFolderIdProvider)).equals(folderBefore);
      check(app.read(pendingOpenWebUiChatSettingsProvider))
          .deepEquals(settingsBefore);
    });

    test('only a send in the app\'s open chat names the tray its page '
        'showed, and only as the message\'s files and context', () async {
      final chatId = await chatOpenInApp('first');
      final harbor = attach('harbor.png');
      final shown = <String>[composerTrayFileKey(harbor)];

      await refused(
        turns.send(SendTurn(chatId: chatId, text: 'Hi', shownTray: shown)),
        ConduitErrorCodes.invalidParams,
      );
      await refused(
        turns.send(
          SendTurn(
            chatId: chatId,
            text: 'Hi',
            openChat: true,
            fileIds: const <String>['file-1'],
            shownTray: shown,
          ),
        ),
        ConduitErrorCodes.invalidParams,
      );

      check(trayNames()).deepEquals(<String>['harbor.png']);
      check(trayLog).isEmpty();
    });

    test('chats.get marks the messages the transcript draws no row for, as '
        'the core\'s row cases skip them', () async {
      final chatId = await chatOpenInApp('first');
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      final fixture = jsonDecode(
        File('../conduit_core/test/fixtures/transcript/row_layout.json')
            .readAsStringSync(),
      ) as Map<String, dynamic>;

      for (final testCase
          in (fixture['cases'] as List<dynamic>).cast<Map<String, dynamic>>()) {
        final raw = (testCase['messages'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        final rows = (testCase['expected'] as List<dynamic>)
            .cast<Map<String, dynamic>>();
        runtime.container.read(chatMessagesProvider.notifier).setMessages([
          for (final (index, message) in raw.indexed)
            ChatMessage(
              id: 'row-$index',
              role: message['role'] as String,
              content: 'Row $index',
              timestamp: DateTime.utc(2026, 12, 9, 10, index),
              metadata: <String, dynamic>{
                if (message['archivedVariant'] == true) 'archivedVariant': true,
                if (message['restoredDecision'] == true)
                  'restoredDesktopDecision': true,
              },
            ),
        ]);

        final detail = await chats.get(chatId);

        // A row the rule skips is in no response group, and only such a
        // row that is not the user's.
        expect(detail!.messages.map((m) => m.hidden).toList(), <bool>[
          for (final (index, row) in rows.indexed)
            raw[index]['role'] != 'user' && (row['group'] as List).isEmpty,
        ], reason: testCase['name'] as String);
      }
    });

    test('messages.copyText gives the text Copy and Share give, from the '
        'transcript chats.get reads', () async {
      final chatId = await chatOpenInApp('first');
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      const toolCall =
          '<details type="tool_calls" done="true">\n'
          '<summary>Tool call</summary>\n'
          '<div>lookup payload</div>\n'
          '</details>';
      DateTime at(int minute) => DateTime.utc(2026, 12, 9, 10, minute);
      final messages = [
        ChatMessage(
          id: 'copy-q',
          role: 'user',
          content: 'How big is &lt;the pond&gt;?  ',
          timestamp: at(0),
        ),
        // A grouped response, as Hermes writes one: a row per step.
        ChatMessage(
          id: 'copy-a1',
          role: 'assistant',
          content: '  Measuring it now.\n\n$toolCall\n',
          timestamp: at(1),
        ),
        ChatMessage(
          id: 'copy-a2',
          role: 'assistant',
          content: 'It is 2 m &amp; round.',
          timestamp: at(2),
          versions: [
            ChatMessageVersion(
              id: 'copy-v1',
              content: 'An earlier &quot;guess&quot;.',
              timestamp: at(2),
            ),
          ],
        ),
        ChatMessage(
          id: 'copy-hidden',
          role: 'assistant',
          content: 'Replaced.',
          timestamp: at(3),
          metadata: const <String, dynamic>{'archivedVariant': true},
        ),
      ];
      final client = await rpcClient(chats);
      // The app's transcript, put in place for each ask: stored nowhere, so
      // a read of the stored chats puts the stored one back.
      Future<Object?> copy(List<String> ids, {int? version}) {
        runtime.container
            .read(chatMessagesProvider.notifier)
            .setMessages(messages);
        return client.sendRequest(
          ConduitMethods.messagesCopyText,
          MessageCopyRef(
            chatId: chatId,
            messageIds: ids,
            version: version,
          ).toJson(),
        );
      }

      Future<String> text(List<String> ids, {int? version}) async =>
          MessageCopyText.fromJson(
            ((await copy(ids, version: version)) as Map)
                .cast<String, dynamic>(),
          ).text;
      Matcher refused(String code) => throwsA(
        isA<json_rpc.RpcException>().having(
          (e) => RpcError.fromException(e).code,
          'code',
          code,
        ),
      );

      expect(await text(['copy-q']), 'How big is &lt;the pond&gt;?  ');
      expect(
        await text(['copy-a1', 'copy-a2']),
        'Measuring it now.\n\nIt is 2 m & round.',
      );
      expect(await text(['copy-a2']), 'It is 2 m & round.');
      expect(await text(['copy-a2'], version: 0), 'An earlier "guess".');
      await expectLater(
        copy(['copy-gone']),
        refused(ConduitErrorCodes.notFound),
      );
      await expectLater(
        copy(['copy-hidden']),
        refused(ConduitErrorCodes.notFound),
      );
      await expectLater(copy([]), refused(ConduitErrorCodes.invalidParams));
      await expectLater(
        copy(['copy-q', 'copy-a1']),
        refused(ConduitErrorCodes.invalidParams),
      );
      // A version is named by its place on the answer only.
      await expectLater(copy(['copy-v1']), refused(ConduitErrorCodes.notFound));
      await expectLater(
        copy(['copy-a2'], version: 1),
        refused(ConduitErrorCodes.notFound),
      );
      for (final ids in [
        ['copy-q'],
        ['copy-a1', 'copy-a2'],
      ]) {
        await expectLater(
          copy(ids, version: 0),
          refused(ConduitErrorCodes.invalidParams),
        );
      }
    });

    test('messages.copyText gives a regenerated answer\'s earlier version, '
        'saved under the answer\'s own id, apart from the answer', () async {
      provider.replies['pond size'] = <String>['First guess.', 'Second guess.'];
      final chatId = await chatOpenInApp('pond size');
      final answerId = runtime.container.read(chatMessagesProvider).last.id;
      show(<String>[chatId]);
      final accepted = await turns.regenerate(
        RegenerateTurn(chatId: chatId, messageId: answerId, model: model),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      final answer = (await chats.get(chatId))!.messages.last;
      // A Direct replay keeps the answer's id, on its saved version too.
      expect(answer.id, answerId);
      expect(answer.versions.single.id, answerId);
      final client = await rpcClient(chats);

      Future<String> copied(MessageCopyRef ref) async =>
          MessageCopyText.fromJson(
            ((await client.sendRequest(
              ConduitMethods.messagesCopyText,
              ref.toJson(),
            )) as Map).cast<String, dynamic>(),
          ).text;

      expect(
        await copied(MessageCopyRef(chatId: chatId, messageIds: [answerId])),
        'Second guess.',
      );
      expect(
        await copied(
          MessageCopyRef(chatId: chatId, messageIds: [answerId], version: 0),
        ),
        'First guess.',
      );
    });

    test('the app\'s open chat is not held for its agent cards: the app shows '
        'them itself', () async {
      final chatId = await chatOpenInApp('first');

      await expectLater(
        turns.holdScope(chatId),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.unsupported,
          ),
        ),
      );
    });

    test('a host with no app of its own, as the desktop\'s daemon, refuses '
        'the app\'s open chat and changes nothing', () async {
      final chatId = await chatOpenInApp('first');
      final transcript = runtime.container.read(chatMessagesProvider);
      final asked = provider.requests.length;
      final daemon = TurnsService(runtime.container, events);
      addTearDown(daemon.dispose);
      final toldBefore = heard.length;
      final unsupported = throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      );

      expect(daemon.openChat, unsupported);
      await expectLater(
        daemon.send(
          SendTurn(
            chatId: chatId,
            model: model,
            text: 'From the Mac',
            openChat: true,
          ),
        ),
        unsupported,
      );
      await expectLater(
        daemon.send(SendTurn(model: model, text: 'A new one', openChat: true)),
        unsupported,
      );

      expect(openInApp()!.id, chatId);
      expect(runtime.container.read(chatMessagesProvider), transcript);
      expect(
        runtime.container.read(chatSessionRegistryProvider).scopes,
        isEmpty,
      );
      expect(provider.requests, hasLength(asked));
      expect(heard.skip(toldBefore), isEmpty);
    });

    test('opening another chat in the app ends what a window showing the '
        'last one is sent', () async {
      final other = await chatOpenInApp('another chat');
      final otherChat = openInApp()!;
      runtime.container.read(activeConversationProvider.notifier).clear();
      final chatId = await chatOpenInApp('first');
      expect(chatId, isNot(other));
      show(<String>[chatId]);

      final running = sendInApp('hold:left Words so far');
      final delta = await hears(
        event(ConduitEvents.turnDelta, text: 'Words so far'),
      );
      final messageId = '${delta.payload['messageId']}';

      final beforeSwitch = heard.length;
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(otherChat);
      await hears(
        (e) =>
            e.event == ConduitEvents.chatsOpenChanged &&
            e.payload['chatId'] == other &&
            heard.indexOf(e) >= beforeSwitch,
      );
      final toldBefore = heard.length;
      expect(turns.isRunning(chatId), isFalse);

      provider.release('left');
      await running;
      // The app's answer ran on: nothing here stopped it.
      expect(await provider.heldDone('left'), isTrue);
      expect(
        heard
            .skip(toldBefore)
            .where((e) => e.payload['messageId'] == messageId)
            .map((e) => e.event),
        isEmpty,
        reason: 'nothing more of the chat no longer open',
      );
    });
  });

  test('a Hermes chat the app keeps open under a new session id tells the '
      'windows its new id', () async {
    final now = DateTime.utc(2026, 12, 8);
    Conversation hermesChat(String session) => markNativeHermesConversation(
      Conversation(
        id: '$kHermesSessionConversationIdPrefix$session',
        title: 'Tide tables',
        createdAt: now,
        updatedAt: now,
        metadata: <String, dynamic>{
          'backend': 'hermes',
          'hermesSessionId': session,
        },
      ),
    );
    final first = hermesChat('harbour-1');
    final moved = hermesChat('harbour-2');
    runtime.container.read(activeConversationProvider.notifier).set(first);
    show(<String>[first.id]);
    await hears(
      (e) =>
          e.event == ConduitEvents.chatsOpenChanged &&
          e.payload['chatId'] == first.id,
    );

    // As a Hermes answer does when the gateway continues it in another
    // session: the chat stays open, under the new session's id.
    runtime.container
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(
          fromId: first.id,
          toId: moved.id,
          namespace: ActiveConversationRemapNamespace.hermes,
        );
    runtime.container.read(activeConversationProvider.notifier).set(moved);

    final remap = RouteRemap.fromJson(
      (await hears(event(ConduitEvents.routeRemap))).payload,
    );
    expect(remap.fromId, first.id);
    expect(remap.toId, moved.id);
    // The same chat, not another one opened.
    expect(
      heard.where(
        (e) =>
            e.event == ConduitEvents.chatsOpenChanged &&
            e.payload['chatId'] == moved.id,
      ),
      isEmpty,
    );
  });

  group('Open WebUI', () {
    late FakeOwuiAuthServer owui;
    late AuthService auth;
    late AccountsService accounts;

    Future<void> certified() async {
      final id = (await accounts.list()).activeAccountId!;
      final done = Completer<void>();
      final watch = runtime.container.listen<String?>(
        openWebUiCertifiedDatabaseServerProvider,
        (_, next) {
          if (next == id && !done.isCompleted) done.complete();
        },
        fireImmediately: true,
      );
      await done.future;
      watch.close();
    }

    Future<void> signIn() async {
      await auth.loginWithPassword(
        const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
      );
      await certified();
    }

    /// The chat the app opens for its next send, once it has one.
    Future<String> opened() async {
      final opened = Completer<String>();
      final watch = runtime.container.listen<Conversation?>(
        activeConversationProvider,
        (_, next) {
          if (next != null && !opened.isCompleted) opened.complete(next.id);
        },
        fireImmediately: true,
      );
      final chatId = await opened.future;
      watch.close();
      return chatId;
    }

    setUp(() async {
      owui = await FakeOwuiAuthServer.start(
        users: const {
          'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        },
      );
      addTearDown(owui.close);
      owui.models = const <String>['harbor-model', 'kiln-model'];
      accounts = AccountsService(
        runtime.container,
        events: events,
        turns: turns,
      );
      addTearDown(accounts.dispose);
      auth = AuthService(runtime.container);
      addTearDown(auth.dispose);
      await accounts.add(
        AddAccount(
          server: ServerDraft(name: 'Lab', url: owui.url),
          force: true,
        ),
      );
      await signIn();
    });

    /// A stored chat with one question and its answer, which the app opens
    /// and a window shows, with the app's composer on the chat's model.
    Future<String> glazeChatOpenInApp() async {
      const chatId = 'chat-glaze';
      owui.chats.seed(chatId, userId: 'user-ada', title: 'Glaze test');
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
            'model': 'harbor-model',
            'done': true,
            'timestamp': 1764000001,
          },
        },
      };
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'harbor-model'));
      // The app opens the chat, as its sidebar does.
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(
              runtime.container,
              loadConversationProvider(chatId).future,
            ),
          );
      show(<String>[chatId]);
      return chatId;
    }

    /// The app's own end of its answers in [chatId]: their last step (a
    /// lookup of the chat's tasks) and the pull it asks for must not outlive
    /// the test.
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
      // And the pull of the chat its end asks for.
      await runtime.container
          .read(syncEngineProvider.notifier)
          .pullChatNow(chatId);
    }

    test('a turn the app starts in its open chat streams to a window that '
        'shows it', () async {
      final chatId = await glazeChatOpenInApp();

      final stream = owui.chats.holdStream = Completer<void>();
      addTearDown(() {
        if (!stream.isCompleted) stream.complete();
      });
      await sendInApp('And then?');
      final started = await hears(event(ConduitEvents.turnStarted));
      final messageId = '${started.payload['messageId']}';
      expect(started.payload['chatId'], chatId);
      await hears(
        (e) =>
            e.event == ConduitEvents.turnDelta &&
            e.payload['messageId'] == messageId &&
            '${e.payload['text']}'.isNotEmpty,
      );
      stream.complete();
      final completed = TurnCompleted.fromJson(
        (await hears(event(ConduitEvents.turnCompleted))).payload,
      );

      await appIdle(chatId);

      expect(completed.messageId, messageId);
      expect(completed.text.trim(), owui.chats.answer);
      expect(heardFor(messageId), contains(ConduitEvents.turnBlocks));
      expect(heardFor(messageId).last, ConduitEvents.turnFinished);
      expect(
        runtime.container.read(chatSessionRegistryProvider).scopes,
        isEmpty,
      );
    });

    test('a send in the app\'s open chat goes with the app composer\'s '
        'switches and tools and leaves them, and its model pick, as they '
        'were', () async {
      final chatId = await glazeChatOpenInApp();
      final app = runtime.container;
      app.read(isManualModelSelectionProvider.notifier).set(false);
      app.read(webSearchEnabledProvider.notifier).set(true);
      app.read(selectedToolIdsProvider.notifier).set(<String>['tool-kiln']);

      final accepted = await turns.send(
        SendTurn(chatId: chatId, text: 'And then?', openChat: true),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      final sent = owui.chats.completions.last;
      expect(sent['tool_ids'], <String>['tool-kiln']);
      expect(app.read(webSearchEnabledProvider), isTrue);
      expect(app.read(selectedToolIdsProvider), <String>['tool-kiln']);
      expect(app.read(isManualModelSelectionProvider), isFalse);
      expect(app.read(selectedModelProvider)?.id, 'harbor-model');
    });

    /// A file attached in the app's composer and uploaded to the server as
    /// [fileId].
    FileUploadState attachUploaded(String name, String fileId) {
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
      runtime.container.read(attachedFilesProvider.notifier)
        ..addFiles([LocalAttachment(file: file, displayName: name)])
        ..updateFileState(file.path, uploaded);
      return uploaded;
    }

    // Between the tray's check and the core taking the context (here, as the
    // model the request names is picked) the person changes the context.
    for (final (label, change) in <(String, void Function(String shownId))>[
      (
        'one shown taken away',
        (shownId) => runtime.container
            .read(contextAttachmentsProvider.notifier)
            .remove(shownId),
      ),
      (
        'one attached',
        (_) => runtime.container
            .read(contextAttachmentsProvider.notifier)
            .addWeb(
              displayName: 'Kiln chart',
              content: 'Cone 6 at the top shelf',
              url: 'https://example.com/kiln',
            ),
      ),
    ]) {
      test('a send naming the context its page showed is refused, writing '
          'nothing, when the context changes before the send takes it '
          '($label)', () async {
        final chatId = await glazeChatOpenInApp();
        final app = runtime.container;
        app
            .read(contextAttachmentsProvider.notifier)
            .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
        final shown = app.read(contextAttachmentsProvider).single;
        final before = app.read(chatMessagesProvider).length;
        final asked = owui.chats.completions.length;
        List<ChatContextAttachment>? changed;
        final picked = app.listen<Model?>(selectedModelProvider, (_, _) {
          if (changed != null) return;
          change(shown.id);
          changed = app.read(contextAttachmentsProvider);
        });
        addTearDown(picked.close);

        await check(
          turns.send(
            SendTurn(
              chatId: chatId,
              model: 'kiln-model',
              text: 'And then?',
              openChat: true,
              shownTray: <String>[composerTrayContextKey(shown)],
            ),
          ),
        ).throws<RpcError>(
          (it) => it
            ..has((e) => e.code, 'code').equals(ConduitErrorCodes.conflict)
            ..has((e) => e.args['reason'], 'reason').equals('trayChanged'),
        );

        check(changed).isNotNull();
        check(app.read(contextAttachmentsProvider)).deepEquals(changed!);
        check(app.read(chatMessagesProvider)).length.equals(before);
        check(owui.chats.completions).length.equals(asked);
        check(trayLog).deepEquals(<String>['take', 'release']);
      });
    }

    test('a send naming the tray its page showed retires its files once the '
        'message is stored, though sending it on then fails, and is answered '
        'as a send without files is', () async {
      final chatId = await glazeChatOpenInApp();
      // The drain after each message is stored fails.
      drainGate = () async => throw StateError('the outbox drain failed');
      // What the page is told: accepted and how the turn ends, or refused.
      Future<String> outcome(SendTurn request) async {
        final SendTurnAccepted accepted;
        try {
          accepted = await turns.send(request);
        } on RpcError catch (error) {
          return 'refused ${error.code}';
        }
        await hears(
          (e) =>
              e.event == ConduitEvents.turnFinished &&
              e.payload['messageId'] == accepted.assistantMessageId,
        );
        final told = heardFor(accepted.assistantMessageId);
        return 'accepted, then ${told[told.length - 2]}';
      }

      final textOnly = await outcome(
        SendTurn(chatId: chatId, text: 'And then?', openChat: true),
      );
      final uploaded = attachUploaded('kiln-log.pdf', 'file-kiln-log');
      final withTray = await outcome(
        SendTurn(
          chatId: chatId,
          text: 'And after that?',
          openChat: true,
          shownTray: <String>[composerTrayFileKey(uploaded)],
        ),
      );
      drainGate = null;

      check(withTray).equals(textOnly);
      // Stored with the message: never sent again with the next one.
      check(trayNames()).isEmpty();
      check(trayLog).deepEquals(<String>[
        'take kiln-log.pdf',
        'retire kiln-log.pdf',
        'release kiln-log.pdf',
      ]);
    });

    test('a send in the app\'s open chat that names the tray its page showed '
        'sends its uploaded file and its context, and they leave the tray '
        'once the message is admitted', () async {
      final chatId = await glazeChatOpenInApp();
      final app = runtime.container;
      final uploaded = attachUploaded('kiln-log.pdf', 'file-kiln-log');
      app
          .read(contextAttachmentsProvider.notifier)
          .addNote(noteId: 'note-glaze', displayName: 'Glaze notes');
      final note = app.read(contextAttachmentsProvider).single;

      final accepted = await turns.send(
        SendTurn(
          chatId: chatId,
          text: 'And then?',
          openChat: true,
          shownTray: <String>[
            composerTrayFileKey(uploaded),
            composerTrayContextKey(note),
          ],
        ),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      final sent = jsonEncode(owui.chats.completions.last);
      check(sent).contains('file-kiln-log');
      check(sent).contains('note-glaze');
      check(trayNames()).isEmpty();
      check(app.read(contextAttachmentsProvider)).isEmpty();
      check(trayLog).deepEquals(<String>[
        'take kiln-log.pdf',
        'retire kiln-log.pdf',
        'release kiln-log.pdf',
      ]);
    });

    test('a send from a native page through the RPC handler runs on the '
        'app\'s selection and leaves it unpicked, whatever the chat was saved '
        'with', () async {
      final chatId = await glazeChatOpenInApp();
      final app = runtime.container;
      // The person chose another model in the app's composer since.
      final models = await readSettled(app, modelsProvider.future);
      app
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'kiln-model'));
      app.read(isManualModelSelectionProvider.notifier).set(false);
      final modelsService = ModelsService(app, events: events);
      final pipe = StreamChannelController<String>(sync: true);
      final session = RpcSession(
        sessionId: 'page',
        channel: pipe.local,
        system: SystemService(
          paths: testDaemonPaths,
          platform: 'ios',
          daemonVersion: '0.0.0-test',
          requestStop: (_) => fail('nothing here stops the host'),
        ),
        events: events,
        services: () => CoreServices(turns: turns, models: modelsService),
      );
      unawaited(session.listen());
      final client = json_rpc.Peer(pipe.foreign);
      unawaited(client.listen());
      addTearDown(() async {
        await client.close();
        await session.close();
      });
      await client.sendRequest(
        ConduitMethods.systemHandshake,
        const HandshakeRequest(
          protocolVersion: kConduitProtocolVersion,
          clientName: 'test',
          clientVersion: '0.0.0',
          windowKind: WindowKind.headless,
          locale: 'en',
        ).toJson(),
      );

      final accepted = SendTurnAccepted.fromJson(
        (await client.sendRequest(
          ConduitMethods.turnsSend,
          const SendTurn(
            chatId: 'chat-glaze',
            text: 'And then?',
            openChat: true,
          ).toJson(),
        ) as Map).cast<String, dynamic>(),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      expect(owui.chats.completions.last['model'], 'kiln-model');
      expect(app.read(selectedModelProvider)?.id, 'kiln-model');
      expect(app.read(isManualModelSelectionProvider), isFalse);
    });

    test('a Regenerate in the app\'s open chat runs on, and is checked '
        'against, the app\'s selection, not a model a window would have '
        'chosen', () async {
      final chatId = await glazeChatOpenInApp();
      final app = runtime.container;
      final models = await readSettled(app, modelsProvider.future);
      app
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'kiln-model'));

      final accepted = await turns.regenerate(
        RegenerateTurn(chatId: chatId, messageId: 'glaze-a'),
        // A window's resolution the app's chat does not use: once its
        // check refused the turn the app would run.
        selectedNow: () async => 'hermes:agent:gone',
      );
      final started = await hears(
        (e) =>
            e.event == ConduitEvents.turnStarted &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      expect(started.payload['model'], 'kiln-model');
      expect(owui.chats.completions.last['model'], 'kiln-model');
      expect(app.read(selectedModelProvider)?.id, 'kiln-model');
    });

    test('the same answer written again in the app\'s chat is followed '
        'again', () async {
      final chatId = await glazeChatOpenInApp();
      owui.chats.answer = 'Then fire it.';

      for (var round = 1; round <= 2; round++) {
        await continueOpenWebUiAnswer(runtime.container, 'glaze-a');
        final completed = await hears(
          (e) =>
              e.event == ConduitEvents.turnCompleted &&
              heard
                      .where(
                        (h) =>
                            h.event == ConduitEvents.turnCompleted &&
                            h.payload['messageId'] == 'glaze-a',
                      )
                      .length ==
                  round,
        );
        expect(completed.payload['messageId'], 'glaze-a');
        await appIdle(chatId);
      }

      expect(
        heard
            .where(
              (e) =>
                  e.event == ConduitEvents.turnStarted &&
                  e.payload['messageId'] == 'glaze-a',
            )
            .length,
        2,
      );
    });

    test('a window\'s Regenerate marks the answer it replaces as drawing no '
        'row while the new one runs', () async {
      final chatId = await glazeChatOpenInApp();
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      final stream = owui.chats.holdStream = Completer<void>();
      addTearDown(() {
        if (!stream.isCompleted) stream.complete();
      });

      final accepted = await turns.regenerate(
        RegenerateTurn(
          chatId: chatId,
          messageId: 'glaze-a',
          model: 'harbor-model',
        ),
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnStarted &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      final running = (await chats.get(chatId))!.messages;

      expect(
        <String, bool>{for (final m in running) m.id: m.hidden},
        <String, bool>{
          'glaze-q': false,
          'glaze-a': true,
          accepted.assistantMessageId: false,
        },
      );

      stream.complete();
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await appIdle(chatId);

      // Once stored, the replaced answer is a version of the new one.
      final ended = (await chats.get(chatId))!.messages;
      expect(ended.where((m) => m.hidden), isEmpty);
      expect(ended.last.siblingIds, contains('glaze-a'));
      // There each version keeps an id of its own; Copy names it by place.
      expect(ended.last.versions.single.id, 'glaze-a');
      final copied = await chats.copyText(
        MessageCopyRef(chatId: chatId, messageIds: [ended.last.id], version: 0),
      );
      expect(copied.text, 'A day.');
    });

    test('a comparison the app starts streams every answer to a window that '
        'shows the chat', () async {
      final chatId = await glazeChatOpenInApp();
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );

      final answers = await durableCompareSend(
        runtime.container,
        'Which glaze, then?',
        null,
        models: <Model>[
          for (final id in const <String>['harbor-model', 'kiln-model'])
            models.firstWhere((m) => m.id == id),
        ],
      );
      final ids = <String>[for (final a in answers) a.assistantMessageId];
      final started = TurnStarted.fromJson(
        (await hears(event(ConduitEvents.turnStarted))).payload,
      );
      final finished = TurnFinished.fromJson(
        (await hears(event(ConduitEvents.turnFinished))).payload,
      );
      await appIdle(chatId);

      expect(<String>[started.messageId, ...started.companionIds], ids);
      expect(finished.messageId, ids.first);
      // Each answer ends once before the turn does, and the turn starts
      // once. (This fake server runs one model of a comparison; the other's
      // answer ends failed, which is an end all the same. It then writes the
      // first answer again, which the app shows streaming, so that is
      // followed again after the turn's end, and may end again by the time
      // this looks: only the ends before the turn's are this turn's.)
      bool ends(EventEnvelope e) =>
          e.event == ConduitEvents.turnCompleted ||
          e.event == ConduitEvents.turnFailed;
      final finishedAt = heard.indexWhere(
        (e) => e.event == ConduitEvents.turnFinished,
      );
      for (final id in ids) {
        final ended = heard
            .take(finishedAt)
            .where((e) => ends(e) && e.payload['messageId'] == id);
        expect(ended, hasLength(1), reason: 'answer $id');
      }
      expect(
        heard
            .take(finishedAt)
            .where((e) => e.event == ConduitEvents.turnStarted),
        hasLength(1),
      );
    });

    test('the app\'s temporary chat reads as temporary and is saved through '
        'the app', () async {
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      await pickInApp();
      runtime.container.read(temporaryChatEnabledProvider.notifier).set(true);
      final chatId = await chatOpenInApp('A passing thought');

      final detail = await chats.get(chatId);
      expect(detail!.temporary, isTrue);
      expect(detail.abilities.saveTemporary, isTrue);
      expect(detail.messages.map((m) => m.role), <String>['user', 'assistant']);

      final saved = await turns.saveTemporary(chatId);

      expect(saved.chatId, isNot(chatId));
      expect(openInApp()!.id, saved.chatId);
      expect(owui.chats.stored, contains(saved.chatId));
      expect(
        heard.where(
          (e) =>
              e.event == ConduitEvents.routeRemap &&
              e.payload['fromId'] == chatId &&
              e.payload['toId'] == saved.chatId,
        ),
        hasLength(1),
      );
    });

    test('a new chat the app has not stored yet does not read as '
        'temporary', () async {
      final chats = ChatsService(runtime.container, events: events)
        ..turns = turns;
      addTearDown(chats.dispose);
      final models = await readSettled(
        runtime.container,
        modelsProvider.future,
      );
      runtime.container
          .read(selectedModelProvider.notifier)
          .set(models.firstWhere((m) => m.id == 'harbor-model'));
      // The server makes the chat only when the test lets it: until then
      // the app holds it under its `local:` id.
      final made = owui.chats.holdNewChats = Completer<void>();
      owui.chats.newChatAsked = Completer<void>();
      addTearDown(() {
        if (!made.isCompleted) made.complete();
      });

      final sending = sendInApp('A question for later');
      final chatId = await opened();
      await owui.chats.newChatAsked.future;
      final detail = await chats.get(chatId);

      expect(detail!.temporary, isFalse);
      expect(detail.abilities.saveTemporary, isFalse);
      made.complete();
      await sending;
      final stored = await hears(
        (e) =>
            e.event == ConduitEvents.routeRemap &&
            e.payload['fromId'] == chatId,
      );
      await appIdle('${stored.payload['toId']}');
    });

    /// [at]: the save's start, its read of the models, or the server's make.
    Future<void> refused(String at) async {
      await pickInApp();
      final other = await chatOpenInApp('another chat');
      final otherChat = openInApp()!;
      runtime.container.read(activeConversationProvider.notifier).clear();
      runtime.container.read(temporaryChatEnabledProvider.notifier).set(true);
      final chatId = await chatOpenInApp('A passing thought');
      final stored = owui.chats.stored.keys.toSet();
      final models = await holdModelListAtServer(runtime, owui);
      final made = owui.chats.holdNewChats = Completer<void>();
      final saving = turns.saveTemporary(chatId);
      if (at != 'start') await owui.modelsAsked.future;
      if (at == 'create') models.complete();
      if (at == 'create') await owui.chats.newChatAsked.future;
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(otherChat);
      if (!models.isCompleted) models.complete();
      made.complete();

      final refusal = await saving.then<Object?>(
        (forked) => forked,
        onError: (Object error) => error,
      );
      expect((refusal as RpcError).code, ConduitErrorCodes.sessionExpired);
      expect(openInApp()!.id, other);
      if (at != 'create') expect(owui.chats.stored.keys.toSet(), stored);
      expect(heard.where((e) => e.event == ConduitEvents.routeRemap), isEmpty);
    }

    test('a save of the app\'s temporary chat is refused once the app has '
        'opened another, which stays as it was', () async {
      await refused('start');
    });
    test('so is one left while it reads the models', () => refused('models'));
    test('or while the server makes its chat', () => refused('create'));

    test('an answer a window started in a chat the app then opens is told '
        'once', () async {
      final chatId = await glazeChatOpenInApp();
      runtime.container.read(activeConversationProvider.notifier).clear();

      // Not the app's open chat: the window's send runs in a scope of its
      // own.
      final stream = owui.chats.holdStream = Completer<void>();
      addTearDown(() {
        if (!stream.isCompleted) stream.complete();
      });
      final accepted = await turns.send(
        SendTurn(chatId: chatId, model: 'harbor-model', text: 'And then?'),
      );
      show(<String>[chatId]);
      await hears(
        (e) =>
            e.event == ConduitEvents.turnDelta &&
            e.payload['messageId'] == accepted.assistantMessageId &&
            '${e.payload['text']}'.isNotEmpty,
      );

      // The app opens the chat while the answer runs; the window shows it on.
      runtime.container.invalidate(loadConversationProvider(chatId));
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(
              runtime.container,
              loadConversationProvider(chatId).future,
            ),
          );
      show(<String>[chatId]);
      final writing = Completer<void>();
      final watch = runtime.container.listen<List<ChatMessage>>(
        chatMessagesProvider,
        (_, next) {
          if (next.any(
                (m) => m.id == accepted.assistantMessageId && m.isStreaming,
              ) &&
              !writing.isCompleted) {
            writing.complete();
          }
        },
        fireImmediately: true,
      );
      // The app shows the answer running too.
      await writing.future;
      watch.close();
      show(<String>[chatId]);

      stream.complete();
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await turns.settled(chatId);
      await appIdle(chatId);

      for (final name in <String>[
        ConduitEvents.turnStarted,
        ConduitEvents.turnCompleted,
        ConduitEvents.turnFinished,
      ]) {
        expect(
          heard.where(
            (e) =>
                e.event == name &&
                e.payload['messageId'] == accepted.assistantMessageId,
          ),
          hasLength(1),
          reason: name,
        );
      }
    });

    test('an answer a window\'s turn told, written on in the app\'s chat '
        'after it ended, is followed there', () async {
      final chatId = await glazeChatOpenInApp();
      runtime.container.read(activeConversationProvider.notifier).clear();

      // Told by a scope of its own: the chat is not the app's open one.
      final accepted = await turns.send(
        SendTurn(chatId: chatId, model: 'harbor-model', text: 'And then?'),
      );
      show(<String>[chatId]);
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await turns.settled(chatId);
      await appIdle(chatId);

      // The app opens the chat, its scope still lingering, and the answer is
      // continued there.
      runtime.container.invalidate(loadConversationProvider(chatId));
      runtime.container
          .read(activeConversationProvider.notifier)
          .set(
            await readSettled(
              runtime.container,
              loadConversationProvider(chatId).future,
            ),
          );
      show(<String>[chatId]);
      owui.chats.answer = 'Then fire it.';
      await continueOpenWebUiAnswer(
        runtime.container,
        accepted.assistantMessageId,
      );

      bool told(EventEnvelope e, String name) =>
          e.event == name &&
          e.payload['messageId'] == accepted.assistantMessageId;
      await hears(
        (e) =>
            told(e, ConduitEvents.turnCompleted) &&
            heard.where((h) => told(h, ConduitEvents.turnCompleted)).length ==
                2,
      );
      await appIdle(chatId);
      expect(
        heard.where((e) => told(e, ConduitEvents.turnStarted)),
        hasLength(2),
      );
    });

    test('the app\'s own queue changes reach a window that shows its open '
        'chat', () async {
      final chatId = await glazeChatOpenInApp();
      final stream = owui.chats.holdStream = Completer<void>();
      addTearDown(() {
        if (!stream.isCompleted) stream.complete();
      });
      await sendInApp('And then?');
      await hears(
        (e) =>
            e.event == ConduitEvents.turnDelta &&
            '${e.payload['text']}'.isNotEmpty,
      );

      // Queued in the app's own composer, as its page queues a draft behind
      // the running answer.
      expect(
        runtime.container
            .read(chatDraftQueueProvider.notifier)
            .enqueue('And the south side?'),
        isNotNull,
      );
      final queued = QueueState.fromJson(
        (await hears(
          (e) =>
              e.event == ConduitEvents.queueChanged &&
              ((e.payload['drafts'] as List?) ?? const <Object>[]).isNotEmpty,
        )).payload,
      );
      expect(queued.chatId, chatId);
      expect(queued.drafts.map((d) => d.text), <String>['And the south side?']);

      // The draft goes out once the answer ends: the queue is empty again.
      stream.complete();
      final sentAt = heard.indexWhere(
        (e) =>
            e.event == ConduitEvents.queueChanged &&
            ((e.payload['drafts'] as List?) ?? const <Object>[]).isNotEmpty,
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.queueChanged &&
            ((e.payload['drafts'] as List?) ?? const <Object>[]).isEmpty &&
            heard.indexOf(e) > sentAt,
      );
      await hears(
        (e) =>
            e.event == ConduitEvents.turnFinished &&
            heard.indexOf(e) > sentAt &&
            heard.where((f) => f.event == ConduitEvents.turnFinished).length ==
                2,
      );
      await appIdle(chatId);
    });

    test('an account change ends what a window showing the open chat is '
        'sent', () async {
      final lists = owui.chats.holdChatLists = Completer<void>();
      addTearDown(() {
        if (!lists.isCompleted) lists.complete();
      });
      await pickInApp();

      // A Direct answer in a chat Ada's account keeps.
      final running = sendInApp('hold:acct Still going');
      final chatId = await opened();
      show(<String>[chatId]);
      final delta = await hears(
        event(ConduitEvents.turnDelta, text: 'Still going'),
      );
      final messageId = '${delta.payload['messageId']}';

      await signIn();

      final finished = TurnFinished.fromJson(
        (await hears(event(ConduitEvents.turnFinished))).payload,
      );
      expect(finished.messageId, messageId);
      expect(finished.code, ConduitErrorCodes.sessionExpired);
      expect(turns.isRunning(chatId), isFalse);
      final toldBefore = heard.length;
      provider.release('acct');
      await running.then((_) {}, onError: (Object _) {});
      // The app's answer is the app's to stop: nothing here stopped it.
      expect(await provider.heldDone('acct'), isTrue);
      expect(
        heard
            .skip(toldBefore)
            .where((e) => e.payload['messageId'] == messageId)
            .map((e) => e.event),
        isEmpty,
      );

      // The app keeps the chat open: its next answer is told to the window
      // that still shows it.
      expect(openInApp()?.id, chatId);
      await sendInApp('Once more');
      await hears(
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['chatId'] == chatId &&
            e.payload['messageId'] != messageId,
      );
    });
  });
}
