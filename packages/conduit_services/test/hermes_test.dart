@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        ComposerTextInsertion,
        chatComposerTextInsertionTargetId,
        chatMessagesProvider,
        composerTextInsertionProvider;
import 'package:conduit_core/features/hermes/models/hermes_bot.dart';
import 'package:conduit_core/features/hermes/models/hermes_config.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesHeldModelSwitch;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopApiService;
import 'package:conduit_core/features/hermes/services/hermes_history_edit.dart'
    show kHermesModelSwitchKeptKey;
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show
        hermesApiServiceProvider,
        hermesCapabilitiesProvider,
        hermesConfigProvider;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeServerProvider,
        optimizedStorageServiceProvider,
        selectedModelProvider,
        serverConfigsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/fake_hermes_server.dart';
import 'support/core.dart';
import 'support/window.dart';

/// Hermes Agent, against a fake of its API server: the connection,
/// a conversation in a session, an approval, and sessions. Its jobs,
/// catalog and connections are `hermes_admin_test.dart`'s.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeHermesServer hermesServer;
  late HermesService hermes;
  var connected = false;

  /// Hermes saved as the connection in use, as the first test leaves it: a
  /// test that runs alone saves it itself.
  Future<void> connect() async {
    if (connected) return;
    hermes = HermesService(runtime.container, events: EventBus());
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    connected = true;
  }

  /// A Desktop Gateway that pages [rows] as Hermes does, newest first when
  /// asked, saved as the connection in use until the test ends. Rows the
  /// test changes later are what it answers with. While [ignoresOffsets]
  /// says so, every read is answered from the newest row, as a read that
  /// pages by cursor is. [transcript] answers `session.transcript`, a Bot
  /// Chat's read. [afterRead] runs once each read of the rows is answered,
  /// with how many there have been; [beforeAnswer] is waited for before a
  /// read is answered. Returns the queries it was sent; past 40 it refuses
  /// them.
  Future<List<Map<String, String>>> useTailGateway(
    List<Map<String, dynamic>> rows, {
    bool Function()? ignoresOffsets,
    Object? Function(Map<String, dynamic> params)? transcript,
    void Function(int reads)? afterRead,
    Future<void> Function(int reads)? beforeAnswer,
  }) async {
    final queries = <Map<String, String>>[];
    final gatewayServer = await HttpServer.bind(
      InternetAddress.loopbackIPv4,
      0,
    );
    addTearDown(() => gatewayServer.close(force: true));
    gatewayServer.listen((request) async {
      final path = request.uri.path;
      if (path == '/api/ws') {
        final ws = await WebSocketTransformer.upgrade(request);
        ws.add(
          jsonEncode({
            'jsonrpc': '2.0',
            'method': 'event',
            'params': {
              'type': 'gateway.ready',
              'payload': {'session_authority': true},
            },
          }),
        );
        ws.listen((raw) {
          final frame = jsonDecode(raw as String) as Map<String, dynamic>;
          final id = frame['id'];
          final method = frame['method'];
          if (id == null) return;
          if (method == 'session.resume') {
            final sid =
                (frame['params'] as Map)['session_id']?.toString() ?? 'sess-1';
            ws.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': id,
                'result': {
                  'session_id': sid,
                  'stored_session_id': sid,
                  'running': false,
                  'messages': const <Object?>[],
                  'info': {'desktop_protocol': 2},
                },
              }),
            );
            return;
          }
          if (method == 'session.transcript' && transcript != null) {
            final params = Map<String, dynamic>.from(frame['params'] as Map);
            ws.add(
              jsonEncode({
                'jsonrpc': '2.0',
                'id': id,
                'result': transcript(params),
              }),
            );
            return;
          }
          ws.add(jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': const {}}));
        });
        return;
      }
      final response = request.response
        ..statusCode = 200
        ..headers.contentType = ContentType.json;
      if (path == '/api/status') {
        response.write(
          jsonEncode({'auth_required': false, 'gateway_running': true}),
        );
      } else if (path == '/api/sessions/sess-1/messages') {
        queries.add(Map<String, String>.from(request.uri.queryParameters));
        if (queries.length > 40) {
          response.statusCode = 500;
          await response.close();
          return;
        }
        final limit = int.parse(request.uri.queryParameters['limit'] ?? '50');
        final offset = ignoresOffsets?.call() == true
            ? 0
            : int.parse(request.uri.queryParameters['offset'] ?? '0');
        // Only an explicit `latest` reads from the tail, as a gateway's
        // does: a read that asks for another order, or none, gets the chat
        // from its first row.
        final newestFirst = request.uri.queryParameters['order'] == 'latest';
        final List<Map<String, dynamic>> slice;
        if (newestFirst) {
          final end = (rows.length - offset).clamp(0, rows.length);
          final start = (end - limit).clamp(0, end);
          slice = rows.sublist(start, end);
        } else {
          final start = offset.clamp(0, rows.length);
          final end = (start + limit).clamp(0, rows.length);
          slice = rows.sublist(start, end);
        }
        // Read as the rows stood when asked; answered once let go.
        final read = queries.length;
        await beforeAnswer?.call(read);
        response.write(
          jsonEncode({
            'session_id': 'sess-1',
            'messages': slice,
            'pagination': {
              'limit': limit,
              'offset': offset,
              'order': newestFirst ? 'latest' : 'oldest',
              'returned': slice.length,
            },
          }),
        );
        afterRead?.call(read);
      } else {
        response.write('{}');
      }
      await response.close();
    });

    addTearDown(() async {
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      );
    });
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: 'http://127.0.0.1:${gatewayServer.port}',
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'gateway-token',
      ),
    );
    return queries;
  }

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('hermes-test');
    runtime = await startTestCore(temporary);
    hermesServer = await FakeHermesServer.start();
  });

  tearDownAll(() async {
    await hermesServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  test('a connection is tested, saved, and reports what it can do', () async {
    final events = EventBus();
    final changed = <HermesChanged>[];
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.hermesChanged) {
        changed.add(HermesChanged.fromJson(envelope.payload));
      }
    });
    hermes = HermesService(runtime.container, events: events);
    final before = (await hermes.status()).connection;

    var settings = await hermes.settings();
    expect(settings.enabled, isFalse);
    expect(settings.usable, isFalse);

    final wrongKey = await hermes.test(
      HermesSettingsEdit(baseUrl: hermesServer.baseUrl, apiKey: 'wrong'),
    );
    expect(wrongKey.ok, isFalse);
    final right = HermesSettingsEdit(
      baseUrl: hermesServer.baseUrl,
      apiKey: hermesServer.key,
    );
    expect((await hermes.test(right)).ok, isTrue);

    settings = await hermes.saveSettings(right);
    connected = true;
    expect(settings.enabled, isTrue);
    expect(settings.usable, isTrue);
    expect(settings.hasApiKey, isTrue);
    // The key itself never comes back.
    expect(jsonEncode(settings.toJson()), isNot(contains(hermesServer.key)));

    final status = await hermes.status();
    expect(status.reachable, isTrue);
    // Another connection has another name, and hermes.changed says it.
    expect(status.connection, allOf(isNotNull, isNot(before)));
    expect(changed.last.connection, status.connection);
    expect(status.capabilities.jobs, isTrue);
    expect(status.capabilities.runApproval, isTrue);

    // A sign-in asked for another connection than the one in use is
    // refused.
    await expectLater(
      hermes.signIn(
        HermesSignInRequest(connection: '${status.connection}-before'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  test('a conversation is a session, answered through turns', () async {
    final events = EventBus();
    final uiRequests = UiRequestsService(events);
    final turns = TurnsService(
      runtime.container,
      events,
      uiRequests: uiRequests,
      hermes: hermes,
    );
    addTearDown(turns.dispose);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    addTearDown(chats.dispose);

    final completed = <TurnCompleted>[];
    final failed = <TurnFailed>[];
    final asked = <UiRequest>[];
    final askedTwice = Completer<void>();
    final askedThrice = Completer<void>();
    // The next turn of a chat that ends, by chat: true when it completed.
    final ending = <String, Completer<bool>>{};
    events.attach('window', (envelope) {
      switch (envelope.event) {
        case ConduitEvents.turnCompleted:
          final done = TurnCompleted.fromJson(envelope.payload);
          completed.add(done);
          ending.remove(done.chatId)?.complete(true);
        case ConduitEvents.turnFailed:
          final lost = TurnFailed.fromJson(envelope.payload);
          failed.add(lost);
          ending.remove(lost.chatId)?.complete(false);
        case ConduitEvents.uiRequest:
          asked.add(UiRequest.fromJson(envelope.payload));
          if (asked.length == 2) askedTwice.complete();
          if (asked.length == 3) askedThrice.complete();
      }
    });

    // The Hermes model is offered once the connection is usable.
    final models = ModelsService(runtime.container);
    ModelSummary? agent;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (agent == null && DateTime.now().isBefore(deadline)) {
      agent = (await models.list()).models
          .where((m) => m.id.startsWith('hermes:agent:'))
          .firstOrNull;
      if (agent == null) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    expect(agent, isNotNull);

    // With the agent chosen, the `/` menu is its skills.
    await models.select(agent!.id);
    final prompts = await PromptsService(runtime.container).list();
    expect(prompts.prompts.map((p) => p.command), <String>['/review']);

    Future<void> answered(int count) async {
      final until = DateTime.now().add(const Duration(seconds: 20));
      while (completed.length + failed.length < count &&
          DateTime.now().isBefore(until)) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }

    final first = await turns.send(
      SendTurn(text: 'Hello Hermes', model: agent.id),
    );
    subscribeWindow(events, turns, 'window', <String>[first.chatId]);
    expect(first.chatId, startsWith('local:hermes_sess_'));
    await answered(1);
    expect(failed, isEmpty);
    expect(completed.single.text.trim(), 'Echo: Hello Hermes');
    final sessionId = first.chatId.substring('local:hermes_'.length);
    expect(hermesServer.sessions.keys, contains(sessionId));
    expect(hermesServer.runRequests.single['session_id'], sessionId);

    // The second turn replays what came before it.
    await turns.send(
      SendTurn(text: 'And again', model: agent.id, chatId: first.chatId),
    );
    await answered(2);
    expect(completed.last.text.trim(), 'Echo: And again');
    final history =
        hermesServer.runRequests.last['conversation_history'] as List;
    expect(history.map((m) => (m as Map)['content']), <String>[
      'Hello Hermes',
      'Echo: Hello Hermes',
    ]);

    // An approval, asked of the window and answered back to Hermes.
    final waiting = turns.send(
      SendTurn(
        text: 'Please approve the cleanup',
        model: agent.id,
        chatId: first.chatId,
      ),
    );
    await waiting;
    final until = DateTime.now().add(const Duration(seconds: 10));
    while (asked.isEmpty && DateTime.now().isBefore(until)) {
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
    expect(asked.single.kind, UiRequestKind.hermesDecision);
    expect(asked.single.messageCode, 'hermes.approval');
    // A question about this session's send is this chat's, even with an
    // old answer of the session kept in another chat (as an Open WebUI chat
    // keeps a Hermes answer); with no send running, nobody's.
    final other = hermesServer.seedForeign(
      title: 'Seed swap',
      source: 'api_server',
    );
    final otherChat = hermesChatId(other);
    final otherScope = await turns.holdScope(otherChat);
    addTearDown(() => turns.releaseScope(otherChat));
    otherScope.read(chatMessagesProvider.notifier).setMessages(<ChatMessage>[
      ...otherScope.read(chatMessagesProvider),
      ChatMessage(
        id: 'segment-1',
        role: 'assistant',
        content: 'Sow them in rows.',
        timestamp: DateTime.utc(2026, 11, 18),
        metadata: <String, dynamic>{'hermesSessionId': sessionId},
      ),
    ]);
    expect(turns.hermesChatOf(sessionId), first.chatId);
    // A second send running in that other chat too: two running sends
    // hold the session, so a question about it is nobody's (refused, not
    // asked in either chat).
    // The window follows both chats, so each send's answer reaches it.
    subscribeWindow(events, turns, 'window', <String>[first.chatId, otherChat]);
    await turns.send(
      SendTurn(
        text: 'Please approve the seed swap',
        model: agent.id,
        chatId: otherChat,
      ),
    );
    await askedTwice.future;
    expect(asked, hasLength(2));
    expect(turns.hermesChatOf(sessionId), isNull);
    // The core's real question, through the port: refused, asked nowhere.
    final port = DaemonUiRequestPort()
      ..attach(uiRequests)
      ..hermesChatOf = turns.hermesChatOf;
    final held = HermesHeldModelSwitch(
      model: 'demo-model-large',
      sessionId: sessionId,
    );
    expect(await port.confirmHermesModelSwitch(held), isNull);
    expect(asked, hasLength(2), reason: 'a switch was asked with two sends');
    final firstEnds = (ending[first.chatId] = Completer<bool>()).future;
    final otherEnds = (ending[otherChat] = Completer<bool>()).future;
    for (final request in asked) {
      uiRequests.respond(
        UiResponse(requestId: request.requestId, choice: 'once'),
      );
    }
    expect(await firstEnds, isTrue, reason: 'this chat\'s send failed');
    expect(await otherEnds, isTrue, reason: 'the other chat\'s send failed');
    expect(completed.last.text.trim(), 'Approved and done.');
    expect(turns.hermesChatOf(sessionId), isNull);

    // A send that finished stops counting at once, though the sync after it
    // still runs: asked the instant the other chat's answer finishes (its
    // send not yet settled), a switch for this chat's running send is asked
    // here.
    Future<bool?>? switching;
    final stopWatching = events.tap((event, scope, _) {
      if (event == ConduitEvents.turnCompleted &&
          scope == otherChat &&
          switching == null) {
        switching = port.confirmHermesModelSwitch(held);
      }
    });
    await turns.send(
      SendTurn(
        text: 'Please approve the trellis',
        model: agent.id,
        chatId: first.chatId,
      ),
    );
    await askedThrice.future;
    await turns.send(
      SendTurn(text: 'Seed swap notes', model: agent.id, chatId: otherChat),
    );
    await answered(5);
    stopWatching();
    expect(switching, isNotNull, reason: 'the other chat never finished');
    final question = asked.last;
    expect(question.kind, UiRequestKind.hermesModelSwitch);
    expect(question.detail['chatId'], first.chatId);
    uiRequests.respond(
      UiResponse(requestId: question.requestId, choice: 'deny'),
    );
    expect(await switching, isFalse);
    uiRequests.respond(
      UiResponse(requestId: asked[2].requestId, choice: 'once'),
    );
    await answered(6);
    await hermes.delete(other);
    expect(hermesServer.approvals.map((a) => a['choice']), <String>[
      'once',
      'once',
      'once',
    ]);

    // Opened again, from Hermes's own record.
    final detail = await chats.get(first.chatId);
    expect(detail, isNotNull);
    expect(detail!.messages.map((m) => m.content).first, 'Hello Hermes');
    expect(detail.messages, hasLength(8));
    // Read Aloud reads its answers from the same record.
    final answer = detail.messages.lastWhere((m) => m.role == 'assistant');
    expect(
      (await chats.answerFor(first.chatId, answer.id)).content,
      answer.content,
    );

    // Listed, renamed, forked, deleted.
    var sessions = await hermes.sessions();
    expect(sessions.sessions.single.chatId, first.chatId);
    sessions = await hermes.rename(
      HermesRename(id: sessionId, title: 'Echoes'),
    );
    expect(sessions.sessions.single.title, 'Echoes');
    final fork = await hermes.fork(sessionId);
    expect(fork.id, isNot(sessionId));
    sessions = await hermes.delete(fork.id);
    sessions = await hermes.delete(sessionId);
    expect(sessions.sessions, isEmpty);
  });

  test('sessions are pinned, archived, hidden, branched and continued from '
      'another Hermes app', () async {
    final events = EventBus();
    final turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final own = hermesServer.seedForeign(
      title: 'Pond plants',
      source: 'api_server',
      turns: <(String, String)>[
        ('Which plants suit a small pond?', 'Water lilies and irises.'),
        ('And for the edges?', 'Marsh marigolds.'),
      ],
    );
    final cli = hermesServer.seedForeign(
      title: 'Shed shelves',
      turns: <(String, String)>[
        ('How deep should shed shelves be?', 'About 30 cm.'),
      ],
    );

    var listed = await hermes.sessions();
    expect(listed.sessions.map((s) => s.id), containsAll(<String>[own, cli]));
    expect(listed.sessions.firstWhere((s) => s.id == cli).source, 'cli');
    expect(listed.archivedFailed, isFalse);

    // Pinned first; archived into its own row, unpinned; hidden from
    // both, and back.
    listed = await hermes.update(HermesSessionUpdate(id: own, pinned: true));
    expect(listed.sessions.first.id, own);
    expect(listed.sessions.first.pinned, isTrue);
    listed = await hermes.update(HermesSessionUpdate(id: own, archived: true));
    expect(listed.sessions.map((s) => s.id), isNot(contains(own)));
    expect(listed.archived.single.id, own);
    expect(listed.archived.single.pinned, isFalse);
    listed = await hermes.update(HermesSessionUpdate(id: own, archived: false));
    expect(listed.archived, isEmpty);
    listed = await hermes.update(HermesSessionUpdate(id: own, hidden: true));
    expect(listed.sessions.map((s) => s.id), isNot(contains(own)));
    final hidden = await hermes.hidden();
    expect(hidden.sessions.single.id, own);
    expect(hidden.sessions.single.hidden, isTrue);
    listed = await hermes.update(HermesSessionUpdate(id: own, hidden: false));
    expect(listed.sessions.map((s) => s.id), contains(own));
    expect((await hermes.hidden()).sessions, isEmpty);

    // This app's session can be branched from a reply; not undone on the
    // API server, which keeps no transcript to rewind.
    final ownDetail = await chats.get(hermesChatId(own));
    expect(ownDetail!.hermes!.readOnly, isFalse);
    expect(ownDetail.abilities.branchFromHere, isTrue);
    expect(ownDetail.abilities.undoLastTurn, isFalse);
    final firstReply = ownDetail.messages[1];
    final branch = await turns.branchHermes(
      HermesBranch(chatId: hermesChatId(own), messageId: firstReply.id),
    );
    expect(branch.id, isNot(own));
    final branched = await chats.get(branch.chatId);
    expect(branched!.messages.map((m) => m.content), <String>[
      'Which plants suit a small pond?',
      'Water lilies and irises.',
    ]);
    expect(
      (await turns.undoHermes(ChatRef(id: hermesChatId(own)))).ok,
      isFalse,
    );

    // Another app's session opens read-only, then goes on in a copy that
    // keeps its messages here, or through Hermes's fork.
    final detail = await chats.get(hermesChatId(cli));
    expect(detail!.hermes!.readOnly, isTrue);
    expect(detail.hermes!.owner, 'Hermes CLI');
    expect(detail.abilities.branchFromHere, isFalse);
    // Refused by conduitd too, not only left out of its menus.
    final readOnly = throwsA(
      isA<RpcError>().having(
        (e) => e.code,
        'code',
        ConduitErrorCodes.unsupported,
      ),
    );
    await expectLater(
      turns.branchHermes(
        HermesBranch(
          chatId: hermesChatId(cli),
          messageId: detail.messages[1].id,
        ),
      ),
      readOnly,
    );
    await expectLater(
      turns.undoHermes(ChatRef(id: hermesChatId(cli))),
      readOnly,
    );
    final copy = await hermes.continueChat(
      HermesContinue(chatId: hermesChatId(cli), copy: true),
    );
    expect(copy.id, isNot(cli));
    expect(copy.title, 'Shed shelves');
    final copied = await chats.get(copy.chatId);
    expect(copied!.hermes!.readOnly, isFalse);
    expect(copied.messages.map((m) => m.content), <String>[
      'How deep should shed shelves be?',
      'About 30 cm.',
    ]);
    final here = await hermes.continueChat(
      HermesContinue(chatId: hermesChatId(cli)),
    );
    expect(hermesServer.sessions[here.id]!['source'], 'api_server');

    for (final id in <String>[own, cli, branch.id, copy.id, here.id]) {
      await hermes.delete(id);
    }
  });

  test('Mark All as Read on the API server marks its unread sessions read; '
      'one it refuses keeps its dot', () async {
    await connect();
    String unread(String title, {bool refused = false}) {
      final id = hermesServer.seedForeign(title: title, source: 'api_server');
      hermesServer.sessions[id]!
        ..['last_active'] = 2.0
        ..['last_read_at'] = 1.0;
      if (refused) hermesServer.sessions[id]!['refuse_changes'] = true;
      return id;
    }

    final ferry = unread('Ferry times');
    final kite = unread('Kite repairs', refused: true);
    bool? dot(HermesSessions listed, String id) =>
        listed.sessions.firstWhere((s) => s.id == id).unread;
    var listed = await hermes.sessions();
    expect([dot(listed, ferry), dot(listed, kite)], [true, true]);

    final marked = await hermes.markAllRead();
    expect(marked.notMarked, 1);
    expect([
      dot(marked.sessions, ferry),
      dot(marked.sessions, kite),
    ], [false, true]);
    listed = await hermes.sessions();
    expect([dot(listed, ferry), dot(listed, kite)], [false, true]);
  });

  test('scheduled runs leave the lists while Show Scheduled Runs is off, '
      'and the lists say how many', () async {
    await connect();
    final events = EventBus();
    final announced = <String>[];
    events.attach('test', (envelope) => announced.add(envelope.event));
    final watching = HermesService(runtime.container, events: events);
    addTearDown(watching.dispose);
    final settings = CoreSettingsService(runtime.container);
    final shown = settings.get().hermesShowScheduledSessions;
    addTearDown(
      () => settings.set(AppSettingsPatch(hermesShowScheduledSessions: shown)),
    );
    final run = hermesServer.seedForeign(
      title: 'Morning brief',
      source: 'cron',
    );
    addTearDown(() => hermes.delete(run));
    final kept = hermesServer.seedForeign(title: 'Tide tables');
    addTearDown(() => hermes.delete(kept));
    await settings.set(
      const AppSettingsPatch(hermesShowScheduledSessions: true),
    );

    var listed = await hermes.sessions();
    expect(listed.sessions.map((s) => s.id), containsAll(<String>[run, kept]));
    expect(listed.hiddenScheduledRuns, 0);

    await settings.set(
      const AppSettingsPatch(hermesShowScheduledSessions: false),
    );
    expect(settings.get().hermesShowScheduledSessions, isFalse);
    // The windows read the lists again.
    expect(announced, contains(ConduitEvents.hermesChanged));
    listed = await hermes.sessions();
    expect(listed.sessions.map((s) => s.id), contains(kept));
    expect(listed.sessions.map((s) => s.id), isNot(contains(run)));
    expect(listed.hiddenScheduledRuns, 1);

    // A run the user pinned stays.
    listed = await hermes.update(HermesSessionUpdate(id: run, pinned: true));
    expect(listed.sessions.first.id, run);
    expect(listed.hiddenScheduledRuns, 0);
  });

  test("Hermes' prefill goes to its chat's windows; words given back "
      'after a kept model stay in the chat, and the picker stays', () async {
    await connect();
    final events = EventBus();
    final given = <ComposerInsertText>[];
    final prefilled = Completer<(String?, ComposerInsertText)>();
    events.tap((event, scope, payload) {
      if (event != ConduitEvents.composerInsertText) return;
      final text = ComposerInsertText.fromJson(payload);
      given.add(text);
      if (!prefilled.isCompleted) prefilled.complete((scope, text));
    });
    final turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final id = hermesServer.seedForeign(
      title: 'Seed list',
      source: 'api_server',
      turns: <(String, String)>[('Which seeds first?', 'Peas.')],
    );
    addTearDown(() => hermes.delete(id));
    final chatId = hermesChatId(id);
    final scope = await turns.holdScope(chatId);
    addTearDown(() => turns.releaseScope(chatId));
    final picked = runtime.container.read(selectedModelProvider);
    addTearDown(() {
      if (picked != null) {
        runtime.container
            .read(selectedModelProvider.notifier)
            .set(picked, allowHidden: true);
      }
    });
    final takenBack = Completer<void>();
    scope.listen<ComposerTextInsertion?>(composerTextInsertionProvider, (
      before,
      now,
    ) {
      if (before != null && now == null && !takenBack.isCompleted) {
        takenBack.complete();
      }
    });
    final insertion = scope.read(composerTextInsertionProvider.notifier);
    insertion.insert(
      targetId: chatComposerTextInsertionTargetId,
      text: 'Plant the peas in March?',
      onlyIntoEmpty: true,
    );
    await takenBack.future;
    // The chat kept its model: core puts the chat back on it, and the
    // account's picker is left as it is.
    const kept = Model(id: 'hermes:demo-model', name: 'demo-model');
    scope.read(selectedModelProvider.notifier).set(kept, allowHidden: true);
    expect(runtime.container.read(selectedModelProvider)?.id, picked?.id);

    insertion.insert(
      targetId: chatComposerTextInsertionTargetId,
      text: '/plan ',
    );
    final (sentTo, sent) = await prefilled.future;
    expect(sentTo, chatId, reason: 'sent to every window, not the chat\'s');
    expect(sent, ComposerInsertText(chatId: chatId, text: '/plan '));
    expect(given, hasLength(1), reason: 'the kept words reached a window');
    // Never the app-wide composer's.
    expect(runtime.container.read(composerTextInsertionProvider), isNull);
  });

  test('a transcript whose rows have no ids keeps the names a window '
      'was given', () async {
    final events = EventBus();
    final turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final id = hermesServer.seedForeign(
      title: 'Kite knots',
      source: 'api_server',
      rowIds: false,
      turns: <(String, String)>[
        ('Which knot ties a kite line?', 'A bowline holds well.'),
        ('And to join two lines?', 'A double fisherman.'),
      ],
    );
    await hermes.sessions();
    final first = await chats.get(hermesChatId(id));
    // Read again, as a turn's end makes it read.
    hermes.forget(id);
    final again = await chats.get(hermesChatId(id));
    expect(again!.messages.map((m) => m.id), first!.messages.map((m) => m.id));
    // The chat's scope opens from a fresh read and still finds the reply
    // the window names.
    final branch = await turns.branchHermes(
      HermesBranch(chatId: hermesChatId(id), messageId: first.messages[1].id),
    );
    final branched = await chats.get(branch.chatId);
    expect(branched!.messages.map((m) => m.content), <String>[
      'Which knot ties a kite line?',
      'A bowline holds well.',
    ]);
    await hermes.delete(branch.id);
    await hermes.delete(id);
  });

  test('a desktop gateway that signs in natively waits for it', () async {
    addTearDown(
      () => hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      ),
    );
    final saved = await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'nativePkce',
      ),
    );
    expect(saved.desktopSignedIn, isFalse);
    // Kept on the form with its sign-in button, rather than sent on to a
    // chat that cannot answer.
    expect(saved.usable, isFalse);

    // And a message sent anyway is refused as a sign-in, not a connection.
    final events = EventBus();
    final turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final models = ModelsService(runtime.container);
    ModelSummary? agent;
    final deadline = DateTime.now().add(const Duration(seconds: 20));
    while (agent == null && DateTime.now().isBefore(deadline)) {
      agent = (await models.list()).models
          .where((m) => m.id.startsWith('hermes:'))
          .firstOrNull;
      if (agent == null) {
        await Future<void>.delayed(const Duration(milliseconds: 200));
      }
    }
    expect(agent, isNotNull);
    await expectLater(
      turns.send(SendTurn(model: agent!.id, text: 'hello')),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.unauthenticated)
            .having((e) => e.args['backend'], 'backend', 'hermes'),
      ),
    );
  });

  // The gateway's sign-in belongs to the saved address: Test on another
  // one must not send it there.
  test('testing another server does not send the saved sign-in', () async {
    addTearDown(() async {
      await runtime.container
          .read(hermesConfigProvider.notifier)
          .signOutDesktop();
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      );
    });
    const gateway = HermesSettingsEdit(
      baseUrl: '',
      mode: 'desktop',
      desktopAuthKind: 'nativePkce',
    );
    await hermes.saveSettings(gateway.copyWith(baseUrl: hermesServer.baseUrl));
    await runtime.container
        .read(hermesConfigProvider.notifier)
        .nativeCredentialsWriter()(
      HermesDesktopCredentials(
        nativeTokens: HermesDesktopTokenSet(
          accessToken: 'native-access-secret',
          refreshToken: 'native-refresh-secret',
          expiresAt: DateTime.now().add(const Duration(hours: 1)),
        ),
      ),
    );

    final sent = <String>[];
    final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => elsewhere.close(force: true));
    elsewhere.listen((request) async {
      request.headers.forEach(
        (name, values) => sent.add('$name: ${values.join(',')}'),
      );
      await request.drain<void>();
      request.response.statusCode = HttpStatus.notFound;
      await request.response.close();
    });

    await hermes.test(
      gateway.copyWith(baseUrl: 'http://127.0.0.1:${elsewhere.port}'),
    );
    expect(sent, isNotEmpty, reason: 'the other server was asked');
    expect(sent.join('\n'), isNot(contains('native-')));
  });

  // A token typed with another server's address is that server's alone:
  // the saved sign-in and access headers stay with the old one.
  test(
    'a token saved with another address takes no old sign-in there',
    () async {
      final config = runtime.container.read(hermesConfigProvider.notifier);
      addTearDown(() async {
        await config.signOutDesktop();
        await hermes.saveSettings(
          HermesSettingsEdit(
            baseUrl: hermesServer.baseUrl,
            apiKey: hermesServer.key,
          ),
        );
      });
      await config.saveConnection(
        baseUrl: hermesServer.baseUrl,
        mode: HermesBackendMode.desktopGateway,
        desktopAuthKind: HermesDesktopAuthKind.nativePkce,
        desktopCredentialsChanged: true,
        desktopCredentials: HermesDesktopCredentials(
          nativeTokens: HermesDesktopTokenSet(
            accessToken: 'native-access-secret',
            refreshToken: 'native-refresh-secret',
            expiresAt: DateTime.now().add(const Duration(hours: 1)),
          ),
          accessHeaders: const {'X-Gate': 'gate-secret'},
        ),
      );
      final elsewhere = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => elsewhere.close(force: true));

      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: 'http://127.0.0.1:${elsewhere.port}',
          mode: 'desktop',
          desktopAuthKind: 'legacyToken',
          legacyToken: 'new-token',
        ),
      );
      final saved = runtime.container.read(hermesConfigProvider);
      expect(saved.desktopCredentials?.legacyToken, 'new-token');
      expect(saved.desktopCredentials?.nativeTokens, isNull);
      expect(saved.desktopCredentials?.accessHeaders ?? const {}, isEmpty);
    },
  );

  // A session one server listed is that server's: after a switch to
  // another, a session there with the same id is read as that server says,
  // never with the flags the first one gave it.
  test('another server is not told of the last one\'s sessions', () async {
    final other = await FakeHermesServer.start(key: 'other-key');
    final shed = hermesServer.seedForeign(title: 'Shed roof');
    other.sessions[shed] = <String, dynamic>{
      'id': shed,
      'title': 'Barn door',
      'source': 'api_server',
      'updated_at': DateTime.now().toUtc().toIso8601String(),
    };
    other.messages[shed] = <Map<String, dynamic>>[];
    addTearDown(() async {
      hermesServer.sessions.remove(shed);
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      );
      await other.close();
    });
    final listed = await hermes.sessions();
    expect(listed.sessions.firstWhere((s) => s.id == shed).source, 'cli');

    hermesServer.messages[shed] = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm-shed', 'role': 'user', 'content': 'Shed roof'},
    ];
    other.messages[shed] = <Map<String, dynamic>>[
      <String, dynamic>{'id': 'm-barn', 'role': 'user', 'content': 'Barn door'},
    ];
    // Read on the first server, so its words are kept for the chat.
    expect((await hermes.transcript(shed)).single.content, 'Shed roof');

    await hermes.saveSettings(
      HermesSettingsEdit(baseUrl: other.baseUrl, apiKey: other.key),
    );
    expect(
      (await hermes.transcript(shed)).single.content,
      'Barn door',
      reason: 'the first server\'s transcript was shown for this one',
    );
    expect(
      hermes.chatState(shed).readOnly,
      isFalse,
      reason: 'the first server\'s "Hermes CLI" made it read-only here',
    );

    // A read begun on this server and still out at the switch back ends
    // in an error (refused, or its client closed), and keeps nothing for
    // the first server's chat.
    other
      ..messagesAsked = Completer<void>()
      ..holdMessages = Completer<void>();
    final late = expectLater(
      hermes.transcript(shed, reload: true),
      throwsA(isA<RpcError>()),
    );
    // Asked of this server before the switch back.
    await other.messagesAsked.future;
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        apiKey: hermesServer.key,
      ),
    );
    other.holdMessages!.complete();
    await late;
    expect(
      (await hermes.transcript(shed)).single.content,
      'Shed roof',
      reason: 'the other server\'s late read was kept for this one',
    );

    // A read whose read-only check is still finding out what this server
    // can do when the account's server changes: it is refused, and nothing
    // of it is marked or kept.
    await hermes.sessions();
    // What it can do is asked again by the read below.
    runtime.container.invalidate(hermesCapabilitiesProvider);
    // The account's server changes while it is asked.
    final storage = runtime.container.read(optimizedStorageServiceProvider);
    addTearDown(() async {
      await storage.setActiveServerId(null);
      await storage.saveServerConfigs(const <ServerConfig>[]);
      runtime.container
        ..invalidate(serverConfigsProvider)
        ..invalidate(activeServerProvider);
    });
    hermesServer.onCapabilities = () async {
      await storage.saveServerConfigs(const <ServerConfig>[
        ServerConfig(
          id: 'second-server',
          name: 'Second server',
          url: 'https://second.invalid',
        ),
      ]);
      await storage.setActiveServerId('second-server');
      runtime.container
        ..invalidate(serverConfigsProvider)
        ..invalidate(activeServerProvider);
      await runtime.container.read(activeServerProvider.future);
    };
    await expectLater(
      hermes.transcript(shed, reload: true),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.sessionExpired,
        ),
      ),
    );
  });

  // A Desktop Gateway keeps no copied messages for a session it did not
  // write: a copy there would open empty, so none is made.
  test('a gateway makes no copy it cannot give the messages to', () async {
    final pond = hermesServer.seedForeign(
      title: 'Pond pump',
      turns: <(String, String)>[('Which pump size?', 'About 2000 l/h.')],
    );
    addTearDown(() async {
      hermesServer.sessions.remove(pond);
      await hermes.saveSettings(
        HermesSettingsEdit(
          baseUrl: hermesServer.baseUrl,
          apiKey: hermesServer.key,
        ),
      );
    });
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'legacyToken',
        legacyToken: 'gateway-token',
      ),
    );
    final before = hermesServer.sessions.length;
    await expectLater(
      hermes.continueChat(
        HermesContinue(chatId: hermesChatId(pond), copy: true),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
    expect(hermesServer.sessions.length, before);
  });

  test('chosen in onboarding, Hermes is the backend the app is used through, '
      'once it can answer', () async {
    final apiKey = HermesSettingsEdit(
      baseUrl: hermesServer.baseUrl,
      apiKey: hermesServer.key,
    );
    // Saved from settings, Hermes joins whatever the app is used through;
    // with no account here that is nothing yet, so the chooser shows.
    await hermes.saveSettings(apiKey);
    expect(await runtime.needsOnboarding(), isTrue);

    // Chosen in onboarding, a gateway that still has to sign in keeps
    // onboarding open on its form rather than opening a chat it cannot
    // answer in.
    var saved = await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: hermesServer.baseUrl,
        mode: 'desktop',
        desktopAuthKind: 'nativePkce',
        onboarding: true,
      ),
    );
    expect(saved.usable, isFalse);
    expect(await runtime.needsOnboarding(), isTrue);

    // Chosen and able to answer: the chat, as after the phone's "Finish
    // setup", and so after every launch.
    saved = await hermes.saveSettings(apiKey.copyWith(onboarding: true));
    expect(saved.usable, isTrue);
    expect(await runtime.needsOnboarding(), isFalse);
  });

  test('Desktop Gateway chats.get opens on the tail and chats.loadOlder prepends older pages', () async {
    await connect();
    final totalRows = [
      for (var i = 1; i <= 70; i++)
        <String, dynamic>{
          'id': i,
          'role': i.isOdd ? 'user' : 'assistant',
          'content': 'Message $i',
        },
    ];
    final queries = await useTailGateway(totalRows);

    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);

    final chatId = hermesChatId('sess-1');
    final initial = await chats.get(chatId);
    expect(initial, isNotNull);
    expect(initial!.hasOlder, isTrue);
    expect(initial.messages.length, 50);
    expect(initial.messages.first.content, 'Message 21');
    expect(initial.messages.last.content, 'Message 70');
    expect(queries.single['order'], 'latest');
    final firstTailId = initial.messages.first.id;

    // A settled turn drops what the service kept of the transcript, not the
    // window it paged: the chat still says older rows are there.
    hermes.forget('sess-1');
    // Asked before a read refills what was forgotten.
    expect(hermes.hasOlder('sess-1'), isTrue);
    expect((await chats.get(chatId))!.hasOlder, isTrue);

    // The page that uses up the older rows answers with the whole window: a
    // second window that missed pages while this one paged fills them from
    // this answer rather than on a later reread.
    final older = await chats.loadOlder(chatId);
    expect(older.hasOlder, isFalse);
    expect(older.reset, isFalse);
    expect(older.messages.length, 70);
    expect(older.messages.first.content, 'Message 1');
    expect(older.messages.last.content, 'Message 70');
    expect(older.messages[20].id, firstTailId);

    final combined = await chats.get(chatId);
    expect(combined!.hasOlder, isFalse);
    expect(combined.messages.length, 70);
    expect(combined.messages.first.content, 'Message 1');
    expect(combined.messages[20].id, firstTailId);

    // A second window that still shows only the tail asks after everything
    // is loaded: it is given the window this chat holds, without a read.
    final requests = queries.length;
    final forSecondWindow = await hermes.loadOlder('sess-1');
    expect(queries.length, requests);
    expect(forSecondWindow.hasOlder, isFalse);
    expect(forSecondWindow.messages.length, 70);
    expect(forSecondWindow.messages.first.content, 'Message 1');
  });

  // The Mac shows what `chats.get` answers and whether older rows remain: an
  // older page that completes the window while that answer is parsed leaves
  // neither of them as they were.
  test('a chat read while an older page completes its window answers with '
      'that window', () async {
    await connect();
    final rows = [
      for (var i = 1; i <= 70; i++)
        <String, dynamic>{
          'id': i,
          'role': i.isOdd ? 'user' : 'assistant',
          'content': 'Message $i',
        },
    ];
    await useTailGateway(rows);
    final parser = _HeldBlockParser();
    addTearDown(parser.close);
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
      blockParser: parser,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    expect((await chats.get(chatId))!.hasOlder, isTrue);

    // A turn settles, and the chat is read again with its new answer.
    rows.addAll([
      {'id': 71, 'role': 'user', 'content': 'Message 71'},
      {'id': 72, 'role': 'assistant', 'content': 'Message 72'},
    ]);
    hermes.forget('sess-1');
    final parsing = parser.holdNext();
    final reading = chats.get(chatId);
    await parsing.reached;
    final older = await chats.loadOlder(chatId);
    expect(older.hasOlder, isFalse);
    parsing.release();

    final read = (await reading)!;
    expect(read.messages.first.content, 'Message 1');
    expect(read.messages.last.content, 'Message 72');
    expect(read.hasOlder, isFalse);
  });

  // An undo or an edit on the Mac takes rows off the session's end while the
  // chat stays open, so nothing reads it again before an older page is asked
  // for: that page starts where the chat now ends, and the window it
  // completes holds what Hermes holds.
  for (final (change, alter)
      in <(String, void Function(List<Map<String, dynamic>>))>[
        ('an undo', (rows) => rows.removeRange(68, 70)),
        (
          'an edit',
          (rows) => rows
            ..removeRange(58, 70)
            ..addAll([
              {'id': 71, 'role': 'user', 'content': 'Message 59 edited'},
              {'id': 72, 'role': 'assistant', 'content': 'Message 59 answered'},
            ]),
        ),
      ]) {
    test('after $change on the Mac, the older page starts where the chat now '
        'ends', () async {
      await connect();
      final rows = [
        for (var i = 1; i <= 70; i++)
          <String, dynamic>{
            'id': i,
            'role': i.isOdd ? 'user' : 'assistant',
            'content': 'Message $i',
          },
      ];
      await useTailGateway(rows);
      final chats = ChatsService(
        runtime.container,
        events: EventBus(),
        hermes: hermes,
      );
      addTearDown(chats.dispose);
      final chatId = hermesChatId('sess-1');
      final initial = await chats.get(chatId);
      expect(initial!.messages.first.content, 'Message 21');

      alter(rows);
      // What TurnsService does once the change is made.
      hermes.forget('sess-1');
      final older = await chats.loadOlder(chatId);

      expect(older.hasOlder, isFalse);
      expect(older.messages.map((message) => message.content), [
        for (final row in rows) row['content'],
      ]);
    });
  }

  Map<String, dynamic> messageRow(int id) => <String, dynamic>{
    'id': id,
    'role': id.isOdd ? 'user' : 'assistant',
    'content': 'Message $id',
  };

  // A gateway that answers any offset with its newest rows: the walk back
  // after a change cannot meet the rows it holds, so the older page fails
  // as one to try again, rather than read without end or report success.
  // Once offsets are honoured again, the next ask brings the older rows.
  test('an older page after a change fails when the reads stop reaching '
      'back, and the next ask reads it', () async {
    await connect();
    final rows = [for (var i = 1; i <= 70; i++) messageRow(i)];
    var ignoring = false;
    final queries = await useTailGateway(rows, ignoresOffsets: () => ignoring);
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    await chats.get(chatId);

    rows.addAll([for (var i = 71; i <= 130; i++) messageRow(i)]);
    ignoring = true;
    hermes.forget('sess-1');
    final asked = queries.length;
    await expectLater(
      chats.loadOlder(chatId),
      throwsA(isA<RpcError>().having((e) => e.retryable, 'retryable', isTrue)),
    );
    // The newest rows, then the bounded search for the row the walk holds.
    expect(queries.length - asked, inInclusiveRange(2, 6));

    ignoring = false;
    final older = await chats.loadOlder(chatId);

    expect(older.hasOlder, isFalse);
    expect(older.messages.map((message) => message.content), [
      for (var i = 1; i <= 130; i++) 'Message $i',
    ]);
  });

  // Rows arriving between two reads of the walk back move the offsets: the
  // reads meet at a row both hold, and none comes twice.
  test('an older page after a change holds each row once though rows arrive '
      'during it', () async {
    await connect();
    final rows = [for (var i = 1; i <= 70; i++) messageRow(i)];
    var arriveAfter = -1;
    final queries = await useTailGateway(
      rows,
      afterRead: (reads) {
        if (reads == arriveAfter) {
          rows.addAll([messageRow(121), messageRow(122)]);
        }
      },
    );
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    await chats.get(chatId);

    rows.addAll([for (var i = 71; i <= 120; i++) messageRow(i)]);
    hermes.forget('sess-1');
    // Two rows arrive right after the walk back's first read.
    arriveAfter = queries.length + 1;
    final older = await chats.loadOlder(chatId);

    expect(older.messages.map((message) => message.content), [
      for (var i = 1; i <= 120; i++) 'Message $i',
    ]);
  });

  // Another client takes the newest rows off while the Mac holds the newest
  // page, and this chat is not told: the next older page still starts right
  // behind the rows the chat holds, none skipped.
  test('an older page after another client takes rows off starts right '
      'behind the window', () async {
    await connect();
    final rows = [for (var i = 1; i <= 120; i++) messageRow(i)];
    await useTailGateway(rows);
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    expect((await chats.get(chatId))!.messages.first.content, 'Message 71');

    rows.removeRange(110, 120);
    final older = await chats.loadOlder(chatId);

    expect(older.messages.map((message) => message.content), [
      for (var i = 61; i <= 70; i++) 'Message $i',
    ]);
  });

  // A refresh that replaces the window while an older page is read (more
  // rows arrived than a page holds) leaves that page following nothing: it
  // is read again behind the window as it now is, and no row is skipped.
  test('an older page read while a refresh replaces the window is read '
      'again behind the new window', () async {
    await connect();
    final rows = [for (var i = 1; i <= 120; i++) messageRow(i)];
    var holdRead = -1;
    late Future<void> refreshed;
    final queries = await useTailGateway(
      rows,
      beforeAnswer: (read) async {
        if (read != holdRead) return;
        rows.addAll([for (var i = 121; i <= 180; i++) messageRow(i)]);
        refreshed = hermes.transcript('sess-1', reload: true);
        await refreshed;
      },
    );
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    expect((await chats.get(chatId))!.messages.first.content, 'Message 71');

    // The refresh lands while the older page's read is out.
    holdRead = queries.length + 1;
    final older = await chats.loadOlder(chatId);

    expect(older.messages.map((message) => message.content), [
      for (var i = 83; i <= 130; i++) 'Message $i',
    ]);
  });

  // An undo that lands while the older page is read moves the window the
  // read was asked for: the page is read again from the window as it now
  // is, so no row is skipped and the undone turn does not come back.
  test('an older page read while an undo lands is read again from the '
      'window as it now is', () async {
    await connect();
    final rows = [for (var i = 1; i <= 70; i++) messageRow(i)];
    var undoAfter = -1;
    final queries = await useTailGateway(
      rows,
      afterRead: (reads) {
        if (reads != undoAfter) return;
        rows.removeRange(68, 70);
        // What TurnsService does once the undo is made.
        hermes.forget('sess-1');
      },
    );
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    await chats.get(chatId);

    // The undo lands while the older page's read is out.
    undoAfter = queries.length + 1;
    final older = await chats.loadOlder(chatId);

    expect(older.hasOlder, isFalse);
    expect(older.messages.map((message) => message.content), [
      for (final row in rows) row['content'],
    ]);
  });

  // A turn that settled here has no row ids in the chat: the whole window
  // an older page completes calls it what the chat does, or the Mac, which
  // matches messages by id, would show it twice.
  test('the window an older page completes keeps a turn settled here under '
      'its ids', () async {
    await connect();
    final rows = [for (var i = 1; i <= 70; i++) messageRow(i)];
    await useTailGateway(rows);
    final chats = ChatsService(
      runtime.container,
      events: EventBus(),
      hermes: hermes,
    );
    addTearDown(chats.dispose);
    final chatId = hermesChatId('sess-1');
    await chats.get(chatId);
    final shown = await hermes.transcript('sess-1');

    rows.addAll([messageRow(71), messageRow(72)]);
    // What TurnsService does once the turn settles.
    hermes.forget(
      'sess-1',
      latest: [
        ...shown,
        ChatMessage(
          id: 'asked-here',
          role: 'user',
          content: 'Message 71',
          timestamp: DateTime(2026),
        ),
        ChatMessage(
          id: 'answered-here',
          role: 'assistant',
          content: 'Message 72',
          timestamp: DateTime(2026),
        ),
      ],
    );
    final older = await chats.loadOlder(chatId);

    expect(older.hasOlder, isFalse);
    expect(older.messages.map((message) => message.content), [
      for (final row in rows) row['content'],
    ]);
    expect(older.messages.skip(70).map((message) => message.id), [
      'asked-here',
      'answered-here',
    ]);
  });

  // A Bot Chat's older read can come back reset, a fresh slice of its
  // newest rows: the window takes the chat's messages as its scope merges
  // them, which keep what only the chat holds, not the server's rows alone.
  test('a reset older page keeps a prompt only the chat holds', () async {
    await connect();
    Map<String, Object?> botRow(int id) => {
      'row_kind': 'message',
      'row_id': id,
      'role': id.isOdd ? 'user' : 'assistant',
      'text': 'Bot message $id',
    };
    await useTailGateway(
      const [],
      // The reset answers with a fresh slice: rows the first page did not
      // hold.
      transcript: (params) => {
        'session_id': params['session_id'],
        'rows': params['cursor'] == null
            ? [botRow(3), botRow(4)]
            : [botRow(5), botRow(6)],
        'next_cursor': params['cursor'] == null ? 'cursor-1' : null,
        'reset': params['cursor'] != null,
      },
    );
    final service =
        runtime.container.read(hermesApiServiceProvider)!
            as HermesDesktopApiService;
    final stored = await service.openBotChat(
      const HermesBot(name: 'fern', title: 'Fern'),
    );
    final events = EventBus();
    final turns = TurnsService(runtime.container, events, hermes: hermes);
    addTearDown(turns.dispose);
    final chats = ChatsService(
      runtime.container,
      events: events,
      hermes: hermes,
    )..turns = turns;
    addTearDown(chats.dispose);
    final chatId = hermesChatId(stored);
    expect((await chats.get(chatId))!.hasOlder, isTrue);
    final scope = await turns.holdScope(chatId);
    addTearDown(() => turns.releaseScope(chatId));
    scope.read(chatMessagesProvider.notifier).setMessages([
      ...scope.read(chatMessagesProvider),
      ChatMessage(
        id: 'kept-here',
        role: 'user',
        content: 'A prompt kept off a declined model switch',
        timestamp: DateTime(2026),
        metadata: const {kHermesModelSwitchKeptKey: true},
      ),
    ]);

    final older = await chats.loadOlder(chatId);

    expect(older.reset, isTrue);
    expect(older.messages.map((message) => message.id), contains('kept-here'));
    // The server's rows are the reset's, in order: neither of the rows it
    // replaced stays.
    expect(
      older.messages
          .where((message) => message.id != 'kept-here')
          .map((message) => message.content),
      ['Bot message 5', 'Bot message 6'],
    );
  });
}

/// Parses as the daemon does, but holds one batch until the test lets it go.
final class _HeldBlockParser implements BlockParser {
  final InlineBlockParser _inner = InlineBlockParser();
  ({Completer<void> reached, Completer<void> released})? _next;

  /// Holds the next batch: [reached] completes when it starts, and it ends
  /// once [release] is called.
  ({Future<void> reached, void Function() release}) holdNext() {
    final held = (reached: Completer<void>(), released: Completer<void>());
    _next = held;
    return (reached: held.reached.future, release: held.released.complete);
  }

  @override
  bool get isClosed => _inner.isClosed;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) async {
    final held = _next;
    _next = null;
    if (held != null) {
      held.reached.complete();
      await held.released.future;
    }
    return _inner.parseBatch(items);
  }

  @override
  Future<ParsedBlocks> parseStream(StreamBlockRequest request) =>
      _inner.parseStream(request);

  @override
  void releaseStream(int streamId) => _inner.releaseStream(streamId);

  @override
  void close() => _inner.close();

  @override
  Future<void> dispose() => _inner.dispose();
}
