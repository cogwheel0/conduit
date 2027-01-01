@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/database/chat_database_repository.dart'
    show ChatStorageIdentity, ChatStorageKind;
import 'package:conduit_core/database/database_provider.dart'
    show appDatabaseProvider, openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show openWebUiAuthSessionEpochProvider;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_core/sync/sync_engine.dart' show syncEngineProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:conduit_services/src/account_scope.dart'
    show accountSwitchCountProvider;
import 'package:drift/drift.dart' show QueryExecutor, QueryInterceptor;
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';
import 'support/step_clock.dart';
import 'support/watched_locks.dart';
import 'support/window.dart';

/// A chat made here goes by a `local:` id until the server stores it, then
/// by the server's (`route.remap`). A request that still names the old id,
/// from a window that missed the move, is served as the chat it became, and
/// its answer names the chat's current id. Only the active account's moves
/// count.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late EventBus events;
  late TurnsService turns;
  late DirectFilesService files;
  late AccountsService accounts;
  late AuthService auth;
  late ChatsService chats;
  late String model;
  late List<EventEnvelope> heard;
  late _MoveLookups moves;
  late _DrainGate outbox;
  late WatchedLocks locks;
  late ScriptedOpenAi provider;
  late StepClock clock;
  Future<void> Function()? beforeBranchCheck;
  Completer<void>? capAsked;

  setUp(() async {
    beforeBranchCheck = null;
    capAsked = null;
    heard = <EventEnvelope>[];
    temporary = Directory.systemTemp.createTempSync('moved-chat-ids');
    addTearDown(() => temporary.deleteSync(recursive: true));
    moves = _MoveLookups();
    // Nothing made here reaches the server until a test lets it: the outbox
    // drains only past this gate ([reachServer]), never on its own.
    outbox = _DrainGate();
    locks = WatchedLocks();
    runtime = await startTestCore(
      temporary,
      interceptDatabase: (_) => moves,
      outboxDrainGate: outbox.wait,
      overrides: [chatLocksProvider.overrideWithValue(locks)],
    );
    addTearDown(runtime.dispose);
    // Open before the runtime goes, so nothing it waits for stays held.
    addTearDown(outbox.open);
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
        'bob@example.com': (id: 'user-bob', name: 'Bob', password: 'pw-bob'),
      },
    );
    addTearDown(owui.close);
    // Serves chats, so a chat made here reaches the server and moves to its
    // id.
    owui.models = const <String>['harbor-model'];
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    events = EventBus();
    events.attach('window', heard.add);
    // The turns' own waits (a chat settling before its next turn) on a
    // clock that moves only while a test runs ([steps]): none of real time.
    clock = StepClock();
    files = DirectFilesService(
      runtime.container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${temporary.path}/held')..createSync(),
    );
    addTearDown(files.dispose);
    turns = TurnsService(
      runtime.container,
      events,
      now: clock.now,
      pause: clock.pause,
      directFiles: files,
    );
    addTearDown(turns.dispose);
    accounts = AccountsService(runtime.container, events: events, turns: turns);
    addTearDown(accounts.dispose);
    auth = AuthService(runtime.container);
    addTearDown(auth.dispose);
    // The branch check's waits pass at once, and a cap on another wait ends
    // only when a test moves the turns' clock: no test waits on real time.
    chats = ChatsService(
      runtime.container,
      events: events,
      pause: (duration) async {
        if (duration >= const Duration(seconds: 1)) {
          capAsked?.complete();
          capAsked = null;
          return clock.pause(duration);
        }
        await beforeBranchCheck?.call();
      },
    )..turns = turns;
    addTearDown(chats.dispose);
    final saved = await DirectService(runtime.container).save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
  });

  /// The sync cycles a sign-in or a turn asks for, on a timer of the wall
  /// clock, wait at the chat list from now on: none reads or looks up a chat,
  /// or moves one, while the test holds or follows those itself.
  void holdSyncCycles() {
    final lists = owui.chats.holdChatLists = Completer<void>();
    addTearDown(() {
      if (!lists.isCompleted) lists.complete();
    });
  }

  /// A drain asked for now, once it waits at the outbox gate, ahead of any the
  /// test makes next: the one that stores a chat made here once the gate
  /// opens, while one asked for meanwhile, the turn's own, returns at once. It
  /// writes to the outbox before it comes to the gate.
  Future<({Future<void> over})> drainAlreadyWaiting() async {
    final waits = Completer<void>();
    final over = runZoned(
      runtime.container.read(syncEngineProvider.notifier).drainNow,
      zoneValues: {_DrainGate.waits: waits},
    );
    await waits.future;
    return (over: over);
  }

  /// A window's connection to this daemon's chats and turns, as the Mac's
  /// is: requests go through the protocol's handlers.
  Future<json_rpc.Peer> rpcWindow() async {
    final pipe = StreamChannelController<String>(sync: true);
    final session = RpcSession(
      sessionId: 'window',
      channel: pipe.local,
      system: SystemService(
        paths: testDaemonPaths,
        platform: 'macos',
        daemonVersion: '0.0.0-test',
        requestStop: (_) => fail('nothing here should stop the daemon'),
      ),
      events: events,
      services: () => CoreServices(chats: chats, turns: turns),
    );
    unawaited(session.listen());
    final peer = json_rpc.Peer(pipe.foreign);
    unawaited(peer.listen());
    addTearDown(() async {
      await peer.close();
      await session.close();
    });
    await peer.sendRequest(
      ConduitMethods.systemHandshake,
      HandshakeRequest(
        protocolVersion: kConduitProtocolVersion,
        clientName: 'test',
        clientVersion: '0.0.0',
        windowKind: WindowKind.headless,
        locale: 'en',
      ).toJson(),
    );
    return peer;
  }

  /// A test whose waits on the turns' clock pass as it runs.
  void step(String name, Future<void> Function() body) =>
      test(name, () => clock.during(body()));

  Future<void> certified(String accountId) async {
    final done = Completer<void>();
    final watch = runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, next) {
        if (next == accountId && !done.isCompleted) done.complete();
      },
      fireImmediately: true,
    );
    await done.future;
    watch.close();
  }

  Future<String> signIn(String email, String password) async {
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    await auth.loginWithPassword(
      PasswordLogin(username: email, password: password),
    );
    final id = (await accounts.list()).activeAccountId!;
    await certified(id);
    return id;
  }

  /// The end of [chatId]'s turn (the one answering [messageId], when
  /// given), as heard already or once it is.
  Future<void> finished(String chatId, {String? messageId}) {
    bool ends(String event, Map<String, dynamic> payload) =>
        event == ConduitEvents.turnFinished &&
        payload['chatId'] == chatId &&
        (messageId == null || payload['messageId'] == messageId);
    if (heard.any((e) => ends(e.event, e.payload))) {
      return Future<void>.value();
    }
    final done = Completer<void>();
    final untap = events.tap((event, _, payload) {
      if (ends(event, payload) && !done.isCompleted) done.complete();
    });
    return done.future.whenComplete(untap);
  }

  /// A chat with one question and its answer, made here and not yet
  /// stored by the server: its `local:` id.
  Future<String> localChat() async {
    final accepted = await turns.send(
      SendTurn(model: model, text: 'Which shelf?'),
    );
    final old = accepted.chatId;
    subscribeWindow(events, turns, 'window', <String>[old]);
    await finished(old);
    return old;
  }

  /// Lets what this device made reach the server: every drain held at the
  /// gate goes, and every later one runs at once.
  void reachServer() => outbox.open();

  /// The id [old] moves to, once the windows are told (`route.remap`).
  Future<String> remapOf(String old) {
    final moved = Completer<String>();
    events.attach('remap-$old', (e) {
      if (e.event == ConduitEvents.routeRemap &&
          e.payload['fromId'] == old &&
          !moved.isCompleted) {
        moved.complete('${e.payload['toId']}');
      }
    });
    return moved.future;
  }

  /// [old] stored by the server, and so moved to its id: that id.
  ///
  /// Returns once the creation has ended too: its op is marked done after the
  /// move ([_MoveLookups.opDone]), so nothing of it is still in flight.
  Future<String> move(String old) async {
    final moved = remapOf(old);
    final created = moves.opDone = Completer<void>();
    reachServer();
    await runtime.container.read(syncEngineProvider.notifier).drainNow();
    final now = await moved;
    await created.future;
    expect(now, isNot(old));
    return now;
  }

  /// The chats the windows are told changed, from now on. Not the list's
  /// own notice, which names none and comes when its debounce ends.
  List<String> toldChanged() {
    final told = <String>[];
    final untap = events.tap((event, _, payload) {
      if (event != ConduitEvents.chatsChanged) return;
      if (payload['chatId'] case final String chatId) told.add(chatId);
    });
    addTearDown(untap);
    return told;
  }

  /// A chat made here and then stored by the server: its old `local:` id
  /// and the server's.
  Future<(String, String)> movedChat() async {
    final old = await localChat();
    return (old, await move(old));
  }

  /// The model list read again from the server, and held there, so the
  /// next request that needs it waits: what lets it go.
  Future<Completer<void>> holdModels() => holdModelListAtServer(runtime, owui);

  step('a chat asked for by its old id answers with its transcript, under '
      'its current id', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, now) = await movedChat();

    final detail = await chats.get(old);
    expect(detail?.summary.id, now);
    expect(detail!.messages.map((m) => m.role).toList(), <String>[
      'user',
      'assistant',
    ]);
  });

  step('a file held for a chat made here goes with a message once the server '
      'has stored the chat', () async {
    await signIn('ada@example.com', 'pw-ada');
    final old = await localChat();
    final note = await files.hold(
      name: 'heron.txt',
      bytes: utf8.encode('Herons at dawn.'),
      model: await turns.modelForTurn(model),
      chatId: old,
      chat: (await files.chatOf(old)).chat,
      contentType: 'text/plain',
      key: 'file-1',
    );
    final now = await move(old);

    final asked = provider.asked('What does the note say?');
    await turns.send(
      SendTurn(
        model: model,
        text: 'What does the note say?',
        chatId: now,
        fileIds: <String>[note.id],
      ),
    );
    expect(jsonEncode(await asked), contains('Herons at dawn.'));
    await finished(now);
  });

  step('a rename and a delete by the old id land on the moved chat', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, now) = await movedChat();

    await chats.rename(old, 'The shelf question');
    expect((await chats.get(now))!.summary.title, 'The shelf question');

    await chats.delete(old);
    expect((await chats.list()).chats.map((c) => c.id), isNot(contains(now)));
  });

  step(
    'a send by the old id continues the moved chat, and makes no other',
    () async {
      await signIn('ada@example.com', 'pw-ada');
      final (old, now) = await movedChat();

      final next = await turns.send(
        SendTurn(model: model, text: 'And the next?', chatId: old),
      );
      expect(next.chatId, now);
      await finished(now);
      expect((await chats.list()).chats.map((c) => c.id), <String>[now]);
      expect((await chats.get(now))!.messages, hasLength(4));
    },
  );

  step(
    'another account never takes a chat by an old id of the last one\'s',
    () async {
      final ada = await signIn('ada@example.com', 'pw-ada');
      final (old, now) = await movedChat();
      final bob = await signIn('bob@example.com', 'pw-bob');

      expect(
        (await chats.get(old))?.messages ?? const <ChatMessageDto>[],
        isEmpty,
      );
      try {
        await chats.rename(old, 'Not Bob\'s to name');
      } on Object {
        // Refused is as good as left alone.
      }
      await accounts.switchTo(AccountRef(accountId: ada));
      await certified(ada);
      expect(
        (await chats.get(now))!.summary.title,
        isNot('Not Bob\'s to name'),
      );
      expect(bob, isNot(ada));
    },
  );

  for (final (what, regenerates, stopFirst, waits) in [
    ('an edit', false, false, false),
    ('an edit', false, true, false),
    ('an edit', false, true, true),
    ('a regenerate', true, false, false),
    ('a regenerate', true, true, false),
  ]) {
    step(
      '$what ${stopFirst ? 'pressed after Stop goes out' : 'before Stop sends nothing'}'
      '${waits ? ', also one that waits itself' : ''}'
      ', while the chat of the one pressed first is still looked up',
      () async {
        await signIn('ada@example.com', 'pw-ada');
        final (old, now) = await movedChat();
        final [question, answer] = (await chats.get(now))!.messages;
        final sent = provider.requests.length;
        final gate = moves.held = Completer<void>();
        moves.asked = Completer<void>();
        Future<Object?> ask(String id) =>
            (regenerates
                    ? turns.regenerate(
                        RegenerateTurn(
                          chatId: id,
                          messageId: answer.id,
                          model: model,
                        ),
                      )
                    : turns.edit(
                        EditTurn(
                          chatId: id,
                          messageId: question.id,
                          text: 'Which drawer?',
                          model: model,
                        ),
                      ))
                .then<Object?>((it) => it, onError: (Object e) => e);
        final Future<void> stopped;
        final Future<Object?> asked;
        if (stopFirst) {
          final models = waits ? await holdModels() : null;
          stopped = turns.stop(old);
          await moves.asked.future;
          asked = ask(now);
          if (models != null) {
            await pumpEventQueue();
            moves.held = null;
            gate.complete();
            await stopped;
            models.complete();
          }
        } else {
          asked = ask(old);
          await moves.asked.future;
          stopped = turns.stop(now);
        }
        moves.held = null;
        if (!gate.isCompleted) gate.complete();
        await stopped;
        final end = await asked;
        if (stopFirst) {
          expect(end, isA<SendTurnAccepted>());
          await finished(
            now,
            messageId: (end! as SendTurnAccepted).assistantMessageId,
          );
        } else {
          expect((end! as RpcError).args['reason'], 'stopped');
        }
        expect(provider.requests.length - sent, stopFirst ? 1 : 0);
      },
    );
  }

  step('an edit that waits as Stop is pressed sends nothing, though its chat moves '
      'after that', () async {
    await signIn('ada@example.com', 'pw-ada');
    final old = await localChat();
    final question = (await chats.get(old))!.messages.first.id;
    final sent = provider.requests.length;
    final models = await holdModels();
    final edited = turns
        .edit(
          EditTurn(
            chatId: old,
            messageId: question,
            text: 'Which drawer?',
            model: model,
          ),
        )
        .then<Object?>((it) => it, onError: (Object e) => e);
    await pumpEventQueue();
    await turns.stop(old);
    await move(old);
    models.complete();
    expect(((await edited)! as RpcError).args['reason'], 'stopped');
    expect(provider.requests.length, sent);
  });

  step(
    'a regenerate and an edit by the old id answer in the moved chat',
    () async {
      await signIn('ada@example.com', 'pw-ada');
      final (old, now) = await movedChat();
      final asked = (await chats.get(now))!.messages;

      final again = await turns.regenerate(
        RegenerateTurn(chatId: old, messageId: asked.last.id),
      );
      expect(again.chatId, now);
      await finished(now, messageId: again.assistantMessageId);

      final edited = await turns.edit(
        EditTurn(chatId: old, messageId: asked.first.id, text: 'Which drawer?'),
      );
      expect(edited.chatId, now);
      await finished(now, messageId: edited.assistantMessageId);

      expect((await chats.list()).chats.map((c) => c.id), <String>[now]);
      final transcript = (await chats.get(now))!.messages;
      expect(transcript.first.content, 'Which drawer?');
      expect(transcript.last.id, edited.assistantMessageId);
    },
  );

  step('a batch naming an old id is refused, and changes nothing, once '
      'another account takes charge while the id is looked up', () async {
    holdSyncCycles();
    final ada = await signIn('ada@example.com', 'pw-ada');
    final (old, now) = await movedChat();
    // Nothing else holds the account's database open as the account
    // changes: the turn that made the chat, and the drain it waited for,
    // are over.
    await turns.settled(now);

    final lookup = moves.held = Completer<void>();
    // Whatever the batch leaves unhandled lands here, not in the test.
    final escaped = <Object>[];
    final refused = Completer<Object?>();
    runZonedGuarded(() {
      chats
          .bulk(
            BulkChats(
              action: BulkChatAction.delete,
              chatIds: <String>[now, old],
            ),
          )
          .then<void>(
            (_) => refused.complete(null),
            onError: (Object error) => refused.complete(error),
          );
    }, (error, _) => escaped.add(error));
    await moves.asked.future;
    final switched = Completer<void>();
    final watch = runtime.container.listen<int>(accountSwitchCountProvider, (
      _,
      _,
    ) {
      if (!switched.isCompleted) switched.complete();
    });
    final bob = signIn('bob@example.com', 'pw-bob');
    await switched.future;
    watch.close();
    moves.held = null;
    lookup.complete();

    expect(
      await refused.future,
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.sessionExpired,
      ),
    );
    await pumpEventQueue();
    expect(escaped, isEmpty);
    final bobId = await bob;
    expect(bobId, isNot(ada));
    expect(owui.chats.stored.keys, contains(now));

    // A batch that also names a chat of the other backend is refused before
    // any of its ids is looked up: no lookup is left for a switch to fail.
    await accounts.switchTo(AccountRef(accountId: ada));
    await certified(ada);
    final held = moves.held = Completer<void>();
    moves.asked = Completer<void>();
    final theirs = ChatStorageIdentity(
      rawId: now,
      storage: ChatStorageKind.libreChat,
    ).scopedId;
    final refusedAgain = Completer<Object?>();
    runZonedGuarded(() {
      chats
          .bulk(
            BulkChats(
              action: BulkChatAction.delete,
              chatIds: <String>[old, theirs],
            ),
          )
          .then<void>(
            (_) => refusedAgain.complete(null),
            onError: (Object error) => refusedAgain.complete(error),
          );
    }, (error, _) => escaped.add(error));
    expect(
      await refusedAgain.future,
      isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.notFound),
    );
    final switchedAgain = Completer<void>();
    final watchAgain = runtime.container.listen<int>(
      accountSwitchCountProvider,
      (_, _) {
        if (!switchedAgain.isCompleted) switchedAgain.complete();
      },
    );
    final toBob = accounts.switchTo(AccountRef(accountId: bobId));
    await switchedAgain.future;
    watchAgain.close();
    moves.held = null;
    held.complete();
    await toBob;
    await pumpEventQueue();
    expect(escaped, isEmpty);
    expect(owui.chats.stored.keys, contains(now));
  });

  step('a send that waits for the models while its chat moves continues '
      'the moved chat', () async {
    await signIn('ada@example.com', 'pw-ada');
    final old = await localChat();
    final models = await holdModels();

    final sending = turns.send(
      SendTurn(model: model, text: 'And the next?', chatId: old),
    );
    await owui.modelsAsked.future;
    final now = await move(old);
    models.complete();

    final accepted = await sending;
    expect(accepted.chatId, now);
    await finished(now, messageId: accepted.assistantMessageId);
    expect((await chats.list()).chats.map((c) => c.id), <String>[now]);
    expect((await chats.get(now))!.messages, hasLength(4));
  });

  step('a call that waits for its model while its chat moves holds the '
      'moved chat', () async {
    await signIn('ada@example.com', 'pw-ada');
    final old = await localChat();
    final models = await holdModels();

    final holding = turns.holdForCall(chatId: old, model: model);
    await owui.modelsAsked.future;
    final now = await move(old);
    models.complete();

    final hold = await holding;
    addTearDown(hold.release);
    expect(hold.chatId, now);
    expect(hold.scope.messages.map((m) => m.role), <String>[
      'user',
      'assistant',
    ]);
  });

  test('a delete whose chat moves while it waits for the chat to settle '
      'tells the windows under its current id', () async {
    await clock.during(signIn('ada@example.com', 'pw-ada'));
    final old = await clock.during(localChat());
    final answer = (await clock.during(chats.get(old)))!.messages.last;
    final told = toldChanged();

    // Outside a step the turns' clock stands still: the delete, which came
    // under `old`, waits there for the chat to settle while it moves.
    final settling = clock.nextPause();
    final deleting = turns.deleteMessages(
      DeleteMessages(chatId: old, messageIds: <String>[answer.id]),
    );
    await settling;
    final now = await move(old);
    await clock.during(deleting);

    expect(told.last, now);
    expect(
      (await clock.during(chats.get(now)))!.messages.map((m) => m.id),
      isNot(contains(answer.id)),
    );
  });

  step('a branch chosen in a chat made here, whose drain moves it, is told '
      'under its current id, and made again there', () async {
    await signIn('ada@example.com', 'pw-ada');
    final storing = (await drainAlreadyWaiting()).over;
    final old = await localChat();
    final transcript = (await chats.get(old))!.messages;
    final answer = transcript.last;
    final moved = remapOf(old);
    // A drain that was waiting already stores the chat, which moves it.
    reachServer();
    final told = toldChanged();
    // The server shows another message as the chat's current one at the
    // first check (a pull from before the switch, another device): the
    // switch is made again, on the chat as it goes now.
    Map<String, dynamic> history() =>
        (owui.chats.stored.values.single['chat']
                as Map<String, dynamic>)['history']
            as Map<String, dynamic>;
    var checks = 0;
    beforeBranchCheck = () async {
      if (checks++ == 0) {
        // On the server, under its id, before the first check.
        await moved;
        history()['currentId'] = transcript.first.id;
        return;
      }
      // The switch made again goes out with whichever drain runs next
      // (a drain asked for while one runs only asks it to run again):
      // checked once the server has it.
      while (history()['currentId'] != answer.id) {
        await (owui.chats.chatSaved = Completer<String>()).future;
      }
    };

    final detail = await chats.setCurrent(
      ChatCurrent(chatId: old, messageId: answer.id),
    );
    final now = await moved;
    await chats.sent();
    expect(detail?.summary.id, isIn([old, now]));
    expect(told.last, now);
    expect(checks, greaterThan(1));
    expect(history()['currentId'], answer.id);
    await storing;
  });

  /// Has the server show [shown] as its one chat's current message at the first check of
  /// a version chosen, so that the chat is read back; that read is held until what
  /// this answers completes, and `asked` says when it came.
  ({Completer<void> read, Completer<void> asked}) serverBehind(String shown) {
    final read = Completer<void>();
    final asked = Completer<void>();
    addTearDown(() {
      if (!read.isCompleted) read.complete();
    });
    var checks = 0;
    beforeBranchCheck = () async {
      if (checks++ > 0) return;
      ((owui.chats.stored.values.single['chat'] as Map)['history']
              as Map)['currentId'] =
          shown;
      owui.chats
        ..holdChatReads = read
        ..chatReadsToPass = 1
        ..chatReadAsked = asked;
    };
    return (read: read, asked: asked);
  }

  String? currentId(String chatId) =>
      ((owui.chats.stored[chatId]!['chat'] as Map)['history']
              as Map)['currentId']
          as String?;

  step('a copy saved just as an older choice is made again stays the one '
      'shown', () async {
    holdSyncCycles();
    await signIn('ada@example.com', 'pw-ada');
    final (_, now) = await movedChat();
    await turns.settled(now);
    final transcript = (await chats.get(now))!.messages;
    final behind = serverBehind(transcript.first.id);
    await chats.setCurrent(
      ChatCurrent(chatId: now, messageId: transcript.last.id),
    );
    await behind.asked.future;
    // The copy waits for the chat's lock, and behind it the choice, which looked
    // at the chat before.
    final locked = Completer<void>();
    final lock = locks.runExclusive(now, () => locked.future);
    final copyWaits = locks.asked(now);
    final copying = chats.editAnswer(
      EditAnswer(
        chatId: now,
        messageId: transcript.last.id,
        text: 'The third.',
        asCopy: true,
      ),
    );
    await copyWaits;
    final choiceWaits = locks.asked(now);
    owui.chats
      ..holdChatReads = null
      ..dropHeldChats = true;
    behind.read.complete();
    await choiceWaits;
    locked.complete();
    await lock;
    await copying;
    await chats.sent();

    final shown = (await chats.get(now))!.messages.last;
    expect(shown.content, 'The third.');
    expect(currentId(now), shown.id);
  });

  /// A chat made here whose create, by a drain that was already waiting,
  /// is held at the server: the turn's notice waits for it. With the chat,
  /// that drain's end, whatever it ends in.
  Future<(String, Future<void>)> creationHeld() async {
    final storing = (await drainAlreadyWaiting()).over;
    owui.chats.holdNewChats = Completer<void>();
    final old = await localChat();
    reachServer();
    await owui.chats.newChatAsked.future;
    return (old, storing.catchError((Object _) {}));
  }

  step('a chat made here that another drain is storing as the account '
      'changes tells the account now in charge nothing of it', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, storing) = await creationHeld();
    final told = toldChanged();

    final bob = await signIn('bob@example.com', 'pw-bob');
    owui.chats.holdNewChats!.complete();
    // The drain that held the create is over, and with it the notice's
    // wait: what it would tell has been told by the next turn of the loop.
    await storing;
    await pumpEventQueue();

    expect(bob, isNotEmpty);
    expect(told, isNot(contains(old)));
    expect(told.where((id) => id.startsWith('chat-')), isEmpty);
  });

  step('a chat that the server made as the account changed is one chat with '
      'its words, once that account is back', () async {
    final ada = await signIn('ada@example.com', 'pw-ada');
    final (old, storing) = await creationHeld();
    final container = runtime.container;
    final left = container.read(appDatabaseProvider)!;
    await signIn('bob@example.com', 'pw-bob');
    await left.close();
    owui.chats.holdNewChats!.complete();
    await storing;
    await owui.chats.storedAs(() => owui.chats.stored.isNotEmpty);
    expect(owui.chats.stored, hasLength(1));

    await accounts.switchTo(AccountRef(accountId: ada));
    await certified(ada);
    final database = container.read(appDatabaseProvider)!;
    // The id could not be stored here: nothing of the server's is known.
    expect([
      for (final chat in await database.select(database.chats).get()) chat.id,
    ], [old]);
    await container.read(syncEngineProvider.notifier).drainNow();

    final chat = (await database.select(database.chats).get()).single;
    expect(chat.id, owui.chats.stored.keys.single);
    expect(
      [for (final m in await database.messagesDao.getForChat(chat.id)) m.content],
      ['Which shelf?', 'Answer to: Which shelf?'],
    );
  });

  step('a chat made here that another drain is storing as the daemon stops '
      'is told under the id it has', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, _) = await creationHeld();
    final told = Completer<void>();
    final untap = events.tap((event, _, payload) {
      if (event == ConduitEvents.chatsChanged &&
          payload['chatId'] == old &&
          !told.isCompleted) {
        told.complete();
      }
    });
    addTearDown(untap);

    runtime.beginShutdown();
    await told.future;
  });

  step('a chat made here whose scope is let go while its create is held is '
      'still told under the id it is stored by', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, storing) = await creationHeld();
    final moved = remapOf(old);
    final told = Completer<String>();
    final untap = events.tap((event, _, payload) {
      if (event != ConduitEvents.chatsChanged || told.isCompleted) return;
      if (payload['chatId'] case final String chatId) told.complete(chatId);
    });
    addTearDown(untap);
    // As a version choice does, or the scope's own linger: nothing is left
    // here that follows the chat to its new id.
    await turns.settled(old);
    turns.forgetIdle(old);
    expect(turns.hasScope(old), isFalse);

    owui.chats.holdNewChats!.complete();
    final now = await moved;
    await storing;
    expect(await told.future, now);
  });

  /// A chat made here whose create waits behind two other chats' saves, as many
  /// as the running drain sends at once: the chat, and what lets them go.
  Future<(String, Completer<void>)> createBehindHeldSaves() async {
    final first = await localChat(), second = await localChat();
    final moved = remapOf(second);
    final others = [await move(first), await moved];
    final held = owui.chats.holdChatSaves = Completer<void>();
    addTearDown(() {
      if (!held.isCompleted) held.complete();
    });
    for (final other in others) {
      owui.chats.chatSaveAsked = Completer<void>();
      final next = await turns.send(
        SendTurn(model: model, text: 'And the drawer?', chatId: other),
      );
      await finished(other, messageId: next.assistantMessageId);
      await owui.chats.chatSaveAsked.future;
    }
    final made = owui.chats.stored.length;
    final old = await localChat();
    expect(owui.chats.stored, hasLength(made));
    return (old, held);
  }

  step('a second message in a chat made here, whose create waits behind '
      "other chats' held saves, starts at once", () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, held) = await createBehindHeldSaves();
    final made = owui.chats.stored.length;

    final next = await turns.send(
      SendTurn(model: model, text: 'And the lid?', chatId: old),
    );
    await finished(next.chatId, messageId: next.assistantMessageId);

    expect(held.isCompleted, isFalse);
    expect(owui.chats.stored, hasLength(made));
    held.complete();
  });

  step("a version choice in a chat made here, behind other chats' held "
      'saves, is answered once its wait is capped', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, held) = await createBehindHeldSaves();
    final answer = (await chats.get(old))!.messages.last;
    final capped = capAsked = Completer<void>();

    final choosing = chats.setCurrent(
      ChatCurrent(chatId: old, messageId: answer.id),
    );
    await capped.future;
    clock.advance(const Duration(minutes: 1));

    await expectLater(
      choosing,
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'reason',
          'unavailable',
        ),
      ),
    );
    expect(held.isCompleted, isFalse);
    held.complete();
  });

  step('a version choice whose chat was stored while it waited is refused '
      'when an answer started there meanwhile', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, held) = await createBehindHeldSaves();
    final answer = (await chats.get(old))!.messages.last;
    final moved = remapOf(old);
    final capped = capAsked = Completer<void>();

    final choosing = chats.setCurrent(
      ChatCurrent(chatId: old, messageId: answer.id),
    );
    // Reported here, not as an unhandled error, if it ends before it is
    // looked at.
    unawaited(choosing.then<void>((_) {}, onError: (Object _) {}));
    await capped.future;
    final next = await turns.send(
      SendTurn(model: model, text: 'hold:lid And the lid?', chatId: old),
    );
    expect(turns.isRunning(next.chatId), isTrue);
    // The other chats' saves go, and the drain stores this chat.
    held.complete();
    await moved;

    await expectLater(
      choosing,
      throwsA(
        isA<RpcError>().having(
          (e) => e.args['reason'],
          'reason',
          'responseRunning',
        ),
      ),
    );
    provider.release('lid');
    await finished(await moved, messageId: next.assistantMessageId);
  });

  step(
    'a version choice waiting for its chat as the account changes is '
    'refused, and reads or tells the account now in charge nothing',
    () async {
      await signIn('ada@example.com', 'pw-ada');
      final (old, held) = await createBehindHeldSaves();
      final answer = (await chats.get(old))!.messages.last;
      final told = toldChanged();
      final capped = capAsked = Completer<void>();

      final choosing = chats.setCurrent(
        ChatCurrent(chatId: old, messageId: answer.id),
      );
      // Refused as soon as the account changes, which can be before this test
      // looks at it: reported there, not as an unhandled error.
      unawaited(choosing.then<void>((_) {}, onError: (Object _) {}));
      await capped.future;
      await signIn('bob@example.com', 'pw-bob');
      final from = owui.requests.length;
      clock.advance(const Duration(minutes: 1));

      await expectLater(
        choosing,
        throwsA(
          isA<RpcError>()
              .having((e) => e.code, 'code', ConduitErrorCodes.sessionExpired)
              .having((e) => e.args['reason'], 'reason', 'account'),
        ),
      );
      expect(
        owui.requests.skip(from),
        isNot(contains('GET /api/v1/chats/$old')),
      );
      expect(told, isNot(contains(old)));
      held.complete();
    },
  );

  step("a turn's notice in a stored chat tells the account now in charge "
      'nothing once the account changes while it reads the chat', () async {
    holdSyncCycles();
    await signIn('ada@example.com', 'pw-ada');
    final (_, now) = await movedChat();
    await turns.settled(now);
    final reads = owui.chats.holdChatReads = Completer<void>();
    addTearDown(() {
      if (!reads.isCompleted) reads.complete();
    });
    owui.chats.chatReadAsked = Completer<void>();
    // A turn that fails has no answer to look for: its notice reads the
    // chat once, then tells.
    final next = await turns.send(
      SendTurn(model: model, text: 'fail', chatId: now),
    );
    await finished(now, messageId: next.assistantMessageId);
    await owui.chats.chatReadAsked.future;
    final told = toldChanged();

    await signIn('bob@example.com', 'pw-bob');
    owui.chats.holdChatReads = null;
    reads.complete();
    // The engine's close waits for the read, and for the sync cycle the
    // sign-in asked for, let go now; what the notice does after the read
    // follows it at once.
    owui.chats.holdChatLists?.complete();
    await runtime.container.read(syncEngineProvider.notifier).close();
    await pumpEventQueue();

    expect(told, isNot(contains(now)));
  });

  step("a merge's notice tells the account now in charge nothing when the "
      'account changes while it merges', () async {
    holdSyncCycles();
    await signIn('ada@example.com', 'pw-ada');
    const chatId = 'chat-drawer';
    final served = owui.chats..seed(chatId, userId: 'user-ada');
    // A comparison already answered, as Open WebUI keeps one: two answers
    // to one question, one per model slot.
    final stamp = DateTime.utc(2026, 11, 20, 9).millisecondsSinceEpoch ~/ 1000;
    Map<String, dynamic> answer(String id, int slot, String text) =>
        <String, dynamic>{
          'id': id,
          'parentId': 'drawer-q',
          'childrenIds': <String>[],
          'role': 'assistant',
          'content': text,
          'model': 'kettle-model',
          'modelIdx': slot,
          'done': true,
          'timestamp': stamp,
        };
    (served.stored[chatId]!['chat'] as Map<String, dynamic>)
      ..['models'] = <String>['kettle-model', 'kettle-model']
      ..['history'] = <String, dynamic>{
        'currentId': 'drawer-a',
        'messages': <String, dynamic>{
          'drawer-q': <String, dynamic>{
            'id': 'drawer-q',
            'parentId': null,
            'childrenIds': <String>['drawer-a', 'drawer-b'],
            'role': 'user',
            'content': 'Which drawer?',
            'models': <String>['kettle-model', 'kettle-model'],
            'timestamp': stamp,
          },
          'drawer-a': answer('drawer-a', 0, 'The top one.'),
          'drawer-b': answer('drawer-b', 1, 'The bottom one.'),
        },
      };
    await runtime.container
        .read(syncEngineProvider.notifier)
        .pullChatNow(chatId);
    final ended = Completer<void>();
    final untap = events.tap((event, _, payload) {
      if (event == ConduitEvents.messagesMerge &&
          payload['running'] == false &&
          !ended.isCompleted) {
        ended.complete();
      }
    });
    addTearDown(untap);
    final words = served.holdStream = Completer<void>();
    addTearDown(() {
      if (!words.isCompleted) words.complete();
    });
    await turns.merge(
      const MergeTurn(
        chatId: chatId,
        messageId: 'drawer-a',
        targetId: 'drawer-a',
      ),
    );
    expect(turns.mergeRunning(chatId), isTrue);
    final told = toldChanged();

    await signIn('bob@example.com', 'pw-bob');
    words.complete();
    await ended.future;
    // The engine's close waits for the notice's read, and for the sync
    // cycle the sign-in asked for, let go now.
    served.holdChatLists?.complete();
    await runtime.container.read(syncEngineProvider.notifier).close();
    await pumpEventQueue();

    expect(told, isNot(contains(chatId)));
  });

  // This device makes the delete and answers it; the server's part follows
  // from the queue.
  step('a message delete whose account changes before its answer goes out is '
      'answered as done, without the chat', () async {
    holdSyncCycles();
    await signIn('ada@example.com', 'pw-ada');
    final (_, now) = await movedChat();
    await turns.settled(now);
    final answer = (await chats.get(now))!.messages.last;
    final window = await rpcWindow();
    // The windows are told of the delete last, before it is answered.
    var changed = false;
    addTearDown(
      events.tap((event, _, payload) {
        if (changed ||
            event != ConduitEvents.chatsChanged ||
            payload['chatId'] != now) {
          return;
        }
        changed = true;
        runtime.container
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider);
      }),
    );

    final done = MessagesDeleted.fromJson(
      (await window.sendRequest(
        ConduitMethods.messagesDelete,
        DeleteMessages(chatId: now, messageIds: <String>[answer.id]).toJson(),
      ) as Map).cast<String, dynamic>(),
    );
    expect(changed, isTrue);
    expect(done.count, 1);
    expect(done.chat, isNull);
  });

  step('a message delete the server makes once another account is in charge '
      'reads nothing under that one', () async {
    holdSyncCycles();
    await signIn('ada@example.com', 'pw-ada');
    final (_, now) = await movedChat();
    await turns.settled(now);
    final answer = (await chats.get(now))!.messages.last;
    final window = await rpcWindow();
    final deletes = owui.chats.holdMessageDeletes = Completer<void>();
    addTearDown(() {
      if (!deletes.isCompleted) deletes.complete();
    });
    owui.chats.messageDeleteAsked = Completer<void>();

    final done = MessagesDeleted.fromJson(
      (await window.sendRequest(
        ConduitMethods.messagesDelete,
        DeleteMessages(chatId: now, messageIds: <String>[answer.id]).toJson(),
      ) as Map).cast<String, dynamic>(),
    );
    expect(done.count, 1);
    expect(done.chat!.messages.map((m) => m.id), isNot(contains(answer.id)));
    await owui.chats.messageDeleteAsked.future;
    await signIn('bob@example.com', 'pw-bob');
    final reads = owui.requests.length;
    owui.chats.holdMessageDeletes = null;
    deletes.complete();
    // The engine's close waits for what the delete does after its answer, and
    // for the sync cycle the sign-in asked for, let go now.
    owui.chats.holdChatLists?.complete();
    await runtime.container.read(syncEngineProvider.notifier).close();
    await pumpEventQueue();

    expect(owui.chats.deletedMessages, contains('$now/${answer.id}'));
    expect(
      owui.requests.skip(reads),
      isNot(contains('GET /api/v1/chats/$now')),
    );
  });

  group('a version choice whose account changes', () {
    step('while it checks the server: the choice stands, and nothing is read '
        'or told under the account now in charge', () async {
      holdSyncCycles();
      await signIn('ada@example.com', 'pw-ada');
      final (_, now) = await movedChat();
      await turns.settled(now);
      final first = (await chats.get(now))!.messages
          .firstWhere((m) => m.role == 'assistant');
      var switched = false;
      var from = 0;
      final answered = Completer<void>();
      beforeBranchCheck = () async {
        if (switched) return;
        switched = true;
        await answered.future;
        await signIn('bob@example.com', 'pw-bob');
        from = owui.requests.length;
      };
      final told = toldChanged();

      final detail = await chats.setCurrent(
        ChatCurrent(chatId: now, messageId: first.id),
      );
      expect(detail?.summary.id, now);
      final toldBefore = told.length;
      answered.complete();
      await chats.sent();

      expect(switched, isTrue);
      expect(
        owui.requests.skip(from),
        isNot(contains('GET /api/v1/chats/$now')),
      );
      expect(told.skip(toldBefore), isNot(contains(now)));
      final history =
          (owui.chats.stored[now]!['chat'] as Map)['history'] as Map;
      expect(history['currentId'], first.id);
    });

    step('while it looks up where its chat went, before the check: the server '
        'is not asked under the account now in charge', () async {
      holdSyncCycles();
      await signIn('ada@example.com', 'pw-ada');
      // Made here and stored by the choice's own sending, so the id it was
      // asked by is looked up again before the server is checked.
      final old = await localChat();
      final answer = (await chats.get(old))!.messages.last;
      final moved = remapOf(old);
      reachServer();
      final lookup = Completer<void>();
      addTearDown(() {
        if (!lookup.isCompleted) lookup.complete();
      });
      final asked = Completer<void>();
      final answered = Completer<void>();
      beforeBranchCheck = () async {
        await answered.future;
        moves
          ..asked = asked
          ..held = lookup;
      };

      await chats.setCurrent(ChatCurrent(chatId: old, messageId: answer.id));
      final now = await moved;
      answered.complete();
      await asked.future;
      await signIn('bob@example.com', 'pw-bob');
      final from = owui.requests.length;
      moves.held = null;
      lookup.complete();
      await chats.sent();

      expect(
        owui.requests.skip(from),
        isNot(contains('GET /api/v1/chats/$now')),
      );
    });

    step('while it reads the chat back to make the choice again: the choice '
        'stands, and it is not made again under the account now in '
        'charge', () async {
      holdSyncCycles();
      await signIn('ada@example.com', 'pw-ada');
      final (_, now) = await movedChat();
      await turns.settled(now);
      final transcript = (await chats.get(now))!.messages;
      final answer = transcript.last;
      final told = toldChanged();
      Map<String, dynamic> history() =>
          (owui.chats.stored[now]!['chat'] as Map<String, dynamic>)['history']
              as Map<String, dynamic>;
      // The server shows another message as current at the first check, so
      // the chat is read back; that read is the one held.
      final pull = Completer<void>();
      final pullAsked = Completer<void>();
      addTearDown(() {
        if (!pull.isCompleted) pull.complete();
      });
      var checks = 0;
      beforeBranchCheck = () async {
        if (checks++ > 0) return;
        history()['currentId'] = transcript.first.id;
        owui.chats
          ..holdChatReads = pull
          ..chatReadsToPass = 1
          ..chatReadAsked = pullAsked;
      };

      await chats.setCurrent(ChatCurrent(chatId: now, messageId: answer.id));
      await pullAsked.future;
      final chosen = told.length;
      await signIn('bob@example.com', 'pw-bob');
      owui.chats.holdChatReads = null;
      pull.complete();
      await chats.sent();

      expect(told.skip(chosen), isNot(contains(now)));
    });

    step('while it makes the choice again: the account now in charge is told '
        'nothing of it', () async {
      holdSyncCycles();
      await signIn('ada@example.com', 'pw-ada');
      final (_, now) = await movedChat();
      await turns.settled(now);
      final transcript = (await chats.get(now))!.messages;
      final behind = serverBehind(transcript.first.id);
      final told = toldChanged();
      await chats.setCurrent(
        ChatCurrent(chatId: now, messageId: transcript.last.id),
      );
      await behind.asked.future;
      var before = 0;
      moves.onChosen = () {
        before = told.length;
        runtime.container
          ..invalidate(openWebUiAuthSessionEpochProvider)
          ..read(openWebUiAuthSessionEpochProvider);
      };
      owui.chats.holdChatReads = null;
      behind.read.complete();
      await chats.sent();

      expect(moves.onChosen, isNull);
      expect(told.skip(before), isNot(contains(now)));
    });

    step('while it looks up its chat to make the choice again: the choice '
        'stands, and its chat is not read under the account now in '
        'charge', () async {
      holdSyncCycles();
      await signIn('ada@example.com', 'pw-ada');
      // Made here and stored by the choice's own drain, so the id it was
      // asked by is looked up again before the choice is made again.
      final old = await localChat();
      final messages = (await chats.get(old))!.messages;
      final answer = messages.last;
      final moved = remapOf(old);
      reachServer();
      // As above, the server shows another message as current; here the
      // chat is read back, and the lookup that follows that read is held.
      final pull = Completer<void>();
      final pullAsked = Completer<void>();
      addTearDown(() {
        if (!pull.isCompleted) pull.complete();
      });
      var checks = 0;
      beforeBranchCheck = () async {
        if (checks++ > 0) return;
        final stored = owui.chats.stored.values.single['chat'];
        ((stored as Map<String, dynamic>)['history']
                as Map<String, dynamic>)['currentId'] =
            messages.first.id;
        owui.chats
          ..holdChatReads = pull
          ..chatReadsToPass = 1
          ..chatReadAsked = pullAsked;
      };

      await chats.setCurrent(ChatCurrent(chatId: old, messageId: answer.id));
      final now = await moved;
      await pullAsked.future;
      moves.asked = Completer<void>();
      final lookup = moves.held = Completer<void>();
      addTearDown(() {
        if (!lookup.isCompleted) lookup.complete();
      });
      owui.chats.holdChatReads = null;
      pull.complete();
      await moves.asked.future;
      await signIn('bob@example.com', 'pw-bob');
      final from = owui.requests.length;
      moves.held = null;
      lookup.complete();
      await chats.sent();

      expect(
        owui.requests.skip(from),
        isNot(contains('GET /api/v1/chats/$now')),
      );
    });
  });

  step('an archive and a rename by a scoped old id reach the server under '
      'the raw current id', () async {
    await signIn('ada@example.com', 'pw-ada');
    final (old, now) = await movedChat();
    final scoped = ChatStorageIdentity(
      rawId: old,
      storage: ChatStorageKind.openWebUi,
    ).scopedId;

    await chats.rename(scoped, 'The shelf question');
    await chats.setArchived(scoped, value: true);
    // The server is told behind the answers.
    await owui.chats.storedAs(
      () => owui.chats.stored[now]!['archived'] == true,
    );
    expect(owui.chats.stored[now]!['title'], 'The shelf question');
  });

  // How a rename and a save of the chat are ordered is tested in the core
  // (`rename_openwebui_conversation_test.dart`); here, what the Mac is told.
  group(
    'a rename of an Open WebUI chat and a save of the chat it overlaps',
    () {
      const renamed = 'The shelf question';

      /// A Direct answer stored in [chatId]: the save of the chat that
      /// carries it goes out next.
      Future<void> answerIn(String chatId) async {
        final next = await turns.send(
          SendTurn(model: model, text: 'And the drawer?', chatId: chatId),
        );
        await finished(chatId, messageId: next.assistantMessageId);
      }

      /// That save, held at the server once it is on its way (it read the
      /// chat, title included, under the chat's lock): what lets it land.
      Future<Completer<void>> saveOnItsWay(String chatId) async {
        final held = owui.chats.holdChatSaves = Completer<void>();
        owui.chats.chatSaveAsked = Completer<void>();
        await answerIn(chatId);
        await owui.chats.chatSaveAsked.future;
        // Only that save: the rename's own write goes through.
        owui.chats.holdChatSaves = null;
        return held;
      }

      step('the rename is answered while the save is out, and is sent behind '
          'it', () async {
        await signIn('ada@example.com', 'pw-ada');
        final (_, now) = await movedChat();
        final save = await saveOnItsWay(now);

        final list = await chats.rename(now, renamed);
        expect(list.chats.singleWhere((c) => c.id == now).title, renamed);
        expect(owui.chats.stored[now]!['title'], isNot(renamed));

        save.complete();
        await owui.chats.storedAs(
          () => owui.chats.stored[now]!['title'] == renamed,
        );
      });
    },
  );
}

/// Holds the lookups of a chat's move (its `chat_remap:` row) while [held]
/// is set; [asked] completes as the first one arrives.
final class _MoveLookups extends QueryInterceptor {
  Completer<void>? held;
  Completer<void> asked = Completer<void>();

  /// Runs once, as a chat's current message is written.
  void Function()? onChosen;

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final updated = await executor.runUpdate(statement, args);
    if (statement.contains('"current_message_id" = ?')) {
      final ran = onChosen;
      onChosen = null;
      ran?.call();
    }
    return updated;
  }

  /// Completed, and cleared, once an outbox op is next marked done (its row
  /// deleted): for a chat made here, the last step of its creation.
  Completer<void>? opDone;

  @override
  Future<int> runDelete(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final deleted = await executor.runDelete(statement, args);
    final done = opDone;
    if (done != null && statement.contains('outbox_ops')) {
      opDone = null;
      done.complete();
    }
    return deleted;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final gate = held;
    if (gate != null &&
        args.any((a) => a is String && a.startsWith('chat_remap:'))) {
      if (!asked.isCompleted) asked.complete();
      await gate.future;
    }
    return executor.runSelect(statement, args);
  }
}

/// What every outbox drain waits for in these tests
/// ([outboxDrainGateProvider]): closed until [open], then open for good.
final class _DrainGate {
  final Completer<void> _opened = Completer<void>();

  /// The zone's key of a completer for as its drain comes here.
  static const waits = #drainWaits;

  Future<void> wait() {
    final came = Zone.current[waits] as Completer<void>?;
    if (came != null && !came.isCompleted) came.complete();
    return _opened.future;
  }

  void open() {
    if (!_opened.isCompleted) _opened.complete();
  }
}
