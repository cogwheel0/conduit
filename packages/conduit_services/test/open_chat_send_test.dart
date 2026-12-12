@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/chat/providers/attached_files_provider.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessagesProvider, durableSend;
import 'package:conduit_core/features/chat/providers/context_attachments_provider.dart'
    show contextAttachmentsProvider;
import 'package:conduit_core/features/chat/providers/remap_route_sync_provider.dart';
import 'package:conduit_core/features/hermes/models/hermes_files_rule.dart'
    show markHermesFile;
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeChatIdsProvider,
        activeConversationProvider,
        loadConversationProvider,
        modelsProvider,
        selectedModelProvider,
        temporaryChatEnabledProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart' show Ref;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// What a native page sends in the app's open chat beyond a plain message:
/// the temporary chat switch, a suggested follow-up while files wait in the
/// tray, and Compare Models with the tray it showed.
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

  setUp(() async {
    heard = <EventEnvelope>[];
    waiting = <(bool Function(EventEnvelope), Completer<EventEnvelope>)>[];
    trayLog = <String>[];
    temporary = Directory.systemTemp.createTempSync('open-chat-send');
    addTearDown(() => temporary.deleteSync(recursive: true));
    runtime = await startTestCore(
      temporary,
      overrides: [composerTraySendProvider.overrideWith(traySend)],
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
    return done.future.timeout(
      const Duration(seconds: 20),
      onTimeout: () => throw StateError(
        'not heard; heard: ${[for (final e in heard) e.event]}',
      ),
    );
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

    test('is refused on a host with no chat of its own', () {
      final daemon = TurnsService(runtime.container, events);
      addTearDown(daemon.dispose);

      check(() => daemon.setTemporary(const ComposerTemporary(on: true)))
          .throws<RpcError>()
          .has((e) => e.code, 'code')
          .equals(ConduitErrorCodes.unsupported);
      check(runtime.container.read(temporaryChatEnabledProvider)).isFalse();
    });
  });

  group('a follow-up', () {
    test('sent while the tray holds a file goes with the tray\'s context and '
        'leaves the file for the next message', () async {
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
      check(sent).contains('note-glaze');
      check(sent).not((it) => it.contains('file-kiln-log'));
      check(trayNames()).deepEquals(<String>['kiln-log.pdf']);
      check(app.read(contextAttachmentsProvider)).isEmpty();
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
  });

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
    // answers are asked with is checked here, not how they stream.
    await hears(
      (e) =>
          e.event == ConduitEvents.turnStarted &&
          e.payload['messageId'] == accepted.assistantMessageId,
    );
    await appIdle(chatId);

    final sent = owui.chats.completions.last;
    check(<Object?>[
      for (final target in sent['message_ids'] as List<Object?>)
        (target! as Map<String, dynamic>)['model_id'],
    ]).deepEquals(<String>['harbor-model', 'kiln-model']);
    check(jsonEncode(sent)).contains('file-kiln-log');
    check(jsonEncode(sent)).contains('note-glaze');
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
        ).equals('harbor-model,kiln-model'),
    );

    check(runtime.container.read(chatMessagesProvider)).length.equals(before);
    check(owui.chats.completions).isEmpty();
    check(trayNames()).deepEquals(<String>['glaze.png']);
    check(trayLog).deepEquals(<String>['take glaze.png', 'release glaze.png']);
  });
}
