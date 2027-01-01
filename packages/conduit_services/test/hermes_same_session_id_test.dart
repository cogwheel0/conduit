@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show directLocalDatabaseProvider;
import 'package:conduit_core/features/chat/composer/composer_draft_store.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopApiService, HermesSessionsRunning;
import 'package:conduit_core/features/hermes/providers/hermes_gone_drafts.dart'
    show hermesDraftOwnerProvider;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_core/providers/app_providers.dart' show modelsProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:riverpod/riverpod.dart' show ProviderContainer;
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';
import 'support/window_client.dart';

const _session = 'stored-1';
const _chat = 'local:hermes_$_session';

/// One Desktop Gateway of the two, with a session of the id both have.
final class _Gateway {
  _Gateway(this.name, this.fake, {required this.listed}) {
    rows = [
      {'id': 1, 'role': 'user', 'content': '$name question'},
      {'id': 2, 'role': 'assistant', 'content': '$name answer'},
    ];
    fake.rest['GET /api/sessions'] = (uri, _) => (
      200,
      {
        'sessions': [
          if (listed && uri.queryParameters['archived'] != 'only')
            {'id': _session, 'title': '$name title'},
        ],
      },
    );
    fake.rest['GET /api/sessions/$_session/messages'] = (uri, _) => (
      200,
      {'messages': uri.queryParameters['offset'] == '0' ? rows : <Object?>[]},
    );
    fake.answers['config.get'] = (_) => {'value': 'medium'};
    fake.answers['session.create'] = (params) => {
      'session_id': 'rt-new-$name',
      'stored_session_id': 'new-$name',
      'info': {'desktop_contract': 8},
    };
    fake.answers['prompt.submit'] = (params) {
      final runtime = '${params['session_id']}';
      scheduleMicrotask(() {
        fake
          ..event(runtime, 'message.start', {})
          ..event(runtime, 'message.complete', {'text': '$name again'})
          ..event(runtime, 'session.info', {'running': false});
      });
      return {'status': 'streaming'};
    };
  }

  final String name;
  final FakeHermesGateway fake;

  /// Whether its list has the session.
  bool listed;
  late List<Map<String, Object?>> rows;

  /// What it was sent that names the session, or anything of [other]'s.
  Iterable<String> mentions(_Gateway other) => [
    for (final (method, params) in fake.calls)
      if ('$params'.contains(_session) || '$params'.contains(other.name))
        '$method $params',
    for (final (method, uri, body) in fake.restCalls)
      if ('$uri'.contains(_session) || '$body'.contains(other.name))
        '$method $uri $body',
  ];
}

/// When an answer ends that was left as another connection came into use.
enum _Ends {
  meanwhile('meanwhile'),
  asItIsTakenUp('as its Hermes takes the chat up again'),
  later('later');

  const _Ends(this.when);

  final String when;
}

final class _Bench {
  _Bench._(
    this.container,
    this.harbour,
    this.orchard,
    this.hermes,
    this.admin,
    this.turns,
    this.chats,
    this.model,
    this._ids,
    this._finished,
    this.events,
  );

  final ProviderContainer container;
  final _Gateway harbour;
  final _Gateway orchard;
  final HermesService hermes;
  final HermesAdminService admin;
  final TurnsService turns;
  final ChatsService chats;
  final String model;
  final Map<_Gateway, String> _ids;
  final Stream<TurnFinished> _finished;
  final EventBus events;

  /// The offers, each answered with [accept].
  final asked = <Map<String, String>>[];
  bool accept = true;

  /// Run while the next offer is up, before it is answered.
  Future<void> Function()? whileAsked;

  /// Harbour in use, with its chat read.
  static Future<_Bench> start({
    bool listed = false,
    Map<String, Object?> orchardReady = const {},
  }) async {
    final temporary = Directory.systemTemp.createTempSync('hermes-same-id');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final linger = TurnsService.lingerAfterTurn;
    TurnsService.lingerAfterTurn = Duration.zero;
    addTearDown(() => TurnsService.lingerAfterTurn = linger);
    final runtime = await startTestCore(
      temporary,
      overrides: hermesSessionWatchWithoutPush(),
    );
    addTearDown(runtime.dispose);
    final container = runtime.container;
    Future<_Gateway> gateway(String name, {required bool listed}) async {
      final fake = await FakeHermesGateway.start();
      addTearDown(fake.close);
      return _Gateway(name, fake, listed: listed);
    }

    final harbour = await gateway('Harbour', listed: true);
    final orchard = await gateway('Orchard', listed: listed);
    orchard.fake.ready = orchardReady;
    final events = EventBus();
    final broker = UiRequestsService(events);
    runtime.window.uiRequests.attach(broker);
    final hermes = HermesService(container, events: events);
    final turns = TurnsService(
      container,
      events,
      uiRequests: broker,
      hermes: hermes,
    );
    addTearDown(turns.dispose);
    final admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
    final chats = ChatsService(container, events: events, hermes: hermes)
      ..turns = turns;
    addTearDown(chats.dispose);
    final finished = StreamController<TurnFinished>.broadcast();
    addTearDown(finished.close);
    final ids = <_Gateway, String>{};
    for (final gateway in [harbour, orchard]) {
      ids[gateway] = (await admin.saveConnection(
        HermesConnectionEdit(
          name: gateway.name,
          baseUrl: gateway.fake.baseUrl,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      )).savedId!;
    }
    await admin.activate(ids[harbour]!);
    await readSettled(container, modelsProvider.future);
    final model = (await ModelsService(container).list()).models
        .firstWhere((m) => m.id.startsWith('hermes:'))
        .id;
    await ModelsService(container).select(model);
    final bench = _Bench._(
      container,
      harbour,
      orchard,
      hermes,
      admin,
      turns,
      chats,
      model,
      ids,
      finished.stream,
      events,
    );
    events.attach('window', (envelope) {
      if (envelope.event == ConduitEvents.turnFinished) {
        finished.add(TurnFinished.fromJson(envelope.payload));
      }
      if (envelope.event == ConduitEvents.uiRequest) {
        final request = UiRequest.fromJson(envelope.payload);
        bench.asked.add(request.messageArgs);
        final first = bench.whileAsked;
        bench.whileAsked = null;
        scheduleMicrotask(() async {
          await first?.call();
          broker.respond(
            UiResponse(
              requestId: request.requestId,
              choice: bench.accept ? 'allow' : 'deny',
            ),
          );
        });
      }
    });
    await hermes.sessions();
    expect(await bench.shown(), ['Harbour question', 'Harbour answer']);
    return bench;
  }

  /// A checkpoint of the chat, asked for under the connection in use, as the
  /// sheet asks.
  HermesCheckpointRef get checkpoint => HermesCheckpointRef(
    chatId: _chat,
    hash: 'b2c3d4e5f6a7',
    connection: hermes.connection.current,
  );

  Future<void> remove(_Gateway gateway) =>
      admin.deleteConnection(_ids[gateway]!);

  Future<void> renameHarbour(String name) => admin.saveConnection(
    HermesConnectionEdit(
      id: _ids[harbour],
      name: name,
      baseUrl: harbour.fake.baseUrl,
      mode: 'desktop',
    ),
  );

  /// Whose answer the chat's last one is said to be: by the message, and by
  /// its row.
  Future<(String?, String?)> answeredBy() async {
    final last = (await chats.get(_chat))!.messages.last;
    return (last.modelName, last.answer?.displayName);
  }

  /// Harbour is saved with another token, as when the user renews it.
  Future<void> renewHarbour() => admin.saveConnection(
    HermesConnectionEdit(
      id: _ids[harbour],
      baseUrl: harbour.fake.baseUrl,
      mode: 'desktop',
      legacyToken: 'renewed-token',
    ),
  );

  Future<void> use(_Gateway gateway) => admin.activate(_ids[gateway]!);

  Future<List<String>> shown() async => [
    for (final message in (await chats.get(_chat))!.messages) message.content,
  ];

  /// A message in the chat; the messages shown once it is answered.
  Future<void> send(String text) async {
    final done = _finished.first;
    await turns.send(SendTurn(chatId: _chat, text: text, model: model));
    await done;
    await pumpEventQueue();
  }
}

/// Two gateways whose sessions share an id: nothing of one is shown, asked
/// or sent as the other's.
void main() {
  test('what is written in a deleted chat is kept again once the server has '
      'the chat again', () async {
    final bench = await _Bench.start();
    bench.harbour.fake.rest['DELETE /api/sessions/$_session'] = (_, _) =>
        (200, {'ok': true});
    final owner = bench.container.read(hermesDraftOwnerProvider);
    final drafts = ComposerDraftStore(
      bench.container.read(directLocalDatabaseProvider),
    );
    Future<void> write() =>
        drafts.save('hermes:$owner', _chat, 'Half a thought');
    await write();
    await bench.hermes.delete(_session);
    await expectLater(write(), throwsStateError);
    // Another Hermes app still had it open, and wrote to it.
    expect(await bench.hermes.transcript(_session), hasLength(2));
    await write();
    expect(await drafts.read('hermes:$owner', _chat), 'Half a thought');

    // Deleted while it was read: that read knows nothing of it since.
    final hold = (
      matches: (Object? _) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    bench.harbour.fake.holds['GET /api/sessions/$_session/messages'] = hold;
    final reading = bench.hermes.transcript(_session, reload: true);
    await hold.arrived.future;
    await bench.hermes.delete(_session);
    hold.release.complete();
    expect(await reading, hasLength(2));
    await expectLater(write(), throwsStateError);
    // Nor is it kept for the next one.
    bench.harbour.rows = [];
    expect(await bench.hermes.transcript(_session), isEmpty);
  });

  test('a deleted chat is listed again once the server has it again, and not '
      'by a list read before', () async {
    final bench = await _Bench.start();
    bench.harbour.fake.rest['DELETE /api/sessions/$_session'] = (_, _) {
      bench.harbour.listed = false;
      return (200, {'ok': true});
    };
    List<String> ids(HermesSessions lists) => [
      for (final session in lists.sessions) session.id,
    ];
    expect(ids(await bench.hermes.sessions()), [_session]);
    final hold = (
      matches: (Object? _) => true,
      arrived: Completer<void>(),
      release: Completer<void>(),
    );
    // The chats are read by then, the archive isn't.
    bench.harbour.fake.holds['GET /api/sessions?archived=only'] = hold;
    final reading = bench.hermes.sessions();
    await hold.arrived.future;
    expect(ids(await bench.hermes.delete(_session)), isEmpty);
    // Another Hermes app still had it open, and wrote to it.
    bench.harbour.listed = true;
    hold.release.complete();
    expect(ids(await reading), isEmpty);
    expect(ids(await bench.hermes.sessions()), [_session]);
  });

  test('a list read before a chat was deleted does not have it, also once its '
      'messages were read since', () async {
    final bench = await _Bench.start();
    final deleted = Completer<void>();
    bench.harbour.fake.rest['DELETE /api/sessions/$_session'] = (_, _) {
      bench.harbour.listed = false;
      deleted.complete();
      return (200, {'ok': true});
    };
    // Both the list read before and the delete's own wait for the archive.
    final release = Completer<void>();
    Future<void> archiveAsked() {
      final arrived = Completer<void>();
      bench.harbour.fake.holds['GET /api/sessions?archived=only'] = (
        matches: (Object? _) => true,
        arrived: arrived,
        release: release,
      );
      return arrived.future;
    }

    final before = archiveAsked();
    final reading = bench.hermes.sessions();
    await before;
    final after = archiveAsked();
    final deleting = bench.hermes.delete(_session);
    await deleted.future;
    await after;
    // Another Hermes app still had it open, and wrote to it.
    expect(await bench.hermes.transcript(_session), hasLength(2));
    release.complete();
    expect([for (final row in (await reading).sessions) row.id], isEmpty);
    await deleting;
  });

  test('a chat left behind is shown and read aloud as it was, and the '
      'connection in use hears nothing of it', () async {
    final bench = await _Bench.start();
    await bench.use(bench.orchard);
    final chat = (await bench.chats.get(_chat))!;
    expect(chat.summary.title, 'Harbour title');
    expect(chat.messages.map((m) => m.content), [
      'Harbour question',
      'Harbour answer',
    ]);
    final answer = await bench.chats.answerFor(_chat, chat.messages.last.id);
    expect(answer.content, 'Harbour answer');
    // Both connections' own agent has one id: the answer says whose it is.
    expect(await bench.answeredBy(), ('Harbour', 'Harbour'));
    for (final asked in <Future<Object?> Function()>[
      () => bench.chats.loadOlder(_chat),
      () => bench.chats.export(
        const ExportChat(chatId: _chat, format: ChatExportFormat.json),
      ),
    ]) {
      await expectLater(asked(), throwsA(isA<RpcError>()));
    }
    expect(bench.orchard.mentions(bench.harbour), isEmpty);
    // Also once that connection is gone.
    await bench.remove(bench.harbour);
    final gone = (await bench.chats.get(_chat))!;
    expect(gone.messages.last.content, 'Harbour answer');
    expect(await bench.answeredBy(), ('Harbour', 'Harbour'));
  });

  for (final inUse in [true, false]) {
    test('a connection renamed ${inUse ? 'in use' : 'when left behind'} keeps '
        'its new name in its chat, also once it is gone', () async {
      final bench = await _Bench.start();
      if (inUse) await bench.renameHarbour('Quay');
      await bench.use(bench.orchard);
      if (!inUse) await bench.renameHarbour('Quay');
      await bench.remove(bench.harbour);
      expect(await bench.answeredBy(), ('Quay', 'Quay'));
    });
  }

  final asks = <(String, String), Future<Object?> Function(_Bench)>{
    ('its checkpoints', 'rollback.list'): (bench) => bench.hermes.checkpoints(
      HermesCheckpointsQuery(
        chatId: _chat,
        connection: bench.hermes.connection.current,
      ),
    ),
    ('what a checkpoint would change', 'rollback.diff'): (bench) =>
        bench.hermes.checkpointDiff(bench.checkpoint),
    ('a restore', 'rollback.restore'): (bench) =>
        bench.turns.restoreHermesCheckpoint(bench.checkpoint),
    ('Continue Here', 'session.branch'): (bench) =>
        bench.hermes.continueChat(const HermesContinue(chatId: _chat)),
  };
  for (final MapEntry(key: (name, method), value: action) in asks.entries) {
    test('$name in a chat left behind: refused, and the connection in use '
        'hears nothing; back on its own, that one is asked', () async {
      final bench = await _Bench.start();
      for (final gateway in [bench.harbour, bench.orchard]) {
        gateway.fake.answers.addAll({
          'rollback.list': (_) => {'enabled': true, 'checkpoints': <Object?>[]},
          'rollback.diff': (_) => {'stat': '', 'diff': ''},
          'rollback.restore': (_) => {'success': true, 'history_removed': 0},
          'session.branch': (_) => {
            'session_id': 'rt-branch',
            'stored_session_id': 'branch-1',
            'parent': _session,
          },
        });
      }
      await bench.use(bench.orchard);
      await expectLater(
        action(bench),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(bench.orchard.mentions(bench.harbour), isEmpty);

      await bench.use(bench.harbour);
      expect(bench.harbour.fake.paramsOf(method), isEmpty);
      await action(bench);
      expect(bench.harbour.fake.paramsOf(method), hasLength(1));
    });
  }

  /// The changes the list's menus ask for, each for the row it was opened on.
  final changes =
      <String, (String, Map<String, dynamic>) Function(HermesSessionDto)>{
        'Rename': (row) => (
          ConduitMethods.hermesRenameSession,
          HermesRename(
            id: row.id,
            title: 'Regatta',
            connection: row.connection,
          ).toJson(),
        ),
        'Delete': (row) => (
          ConduitMethods.hermesDeleteSession,
          HermesSessionRef(id: row.id, connection: row.connection).toJson(),
        ),
        'Archive': (row) => (
          ConduitMethods.hermesSessionsUpdate,
          HermesSessionUpdate(
            id: row.id,
            archived: true,
            connection: row.connection,
          ).toJson(),
        ),
        'Pin': (row) => (
          ConduitMethods.hermesSessionsUpdate,
          HermesSessionUpdate(
            id: row.id,
            pinned: true,
            connection: row.connection,
          ).toJson(),
        ),
        'Fork': (row) => (
          ConduitMethods.hermesForkSession,
          HermesSessionRef(id: row.id, connection: row.connection).toJson(),
        ),
      };
  for (final MapEntry(key: name, value: change) in changes.entries) {
    test('$name on a row of the connection left behind: refused, and the '
        "session of the same id on the one in use isn't touched; on its own "
        'row, that one is asked', () async {
      final bench = await _Bench.start(listed: true);
      final window = await windowClientOver(
        EventBus(),
        () => CoreServices(hermes: bench.hermes),
      );
      for (final gateway in [bench.harbour, bench.orchard]) {
        gateway.fake.rest['GET /api/sessions/$_session/mutation-snapshot'] =
            (_, _) => (200, {'exists': true, 'runtime_revision': 3});
        gateway.fake.answers['session.branch'] = (_) => {
          'session_id': 'rt-branch',
          'stored_session_id': 'branch-1',
        };
      }
      Future<HermesSessionDto> row() async => HermesSessions.fromJson(
        await window.sendRequest(ConduitMethods.hermesSessions)
            as Map<String, dynamic>,
      ).sessions.single;
      final left = await row();
      await bench.use(bench.orchard);
      final own = await row();
      expect((left.id, left.title), (own.id, 'Harbour title'));
      expect(own.title, 'Orchard title');
      final before = bench.orchard.mentions(bench.harbour).length;

      final (method, params) = change(left);
      await expectLater(
        window.sendRequest(method, params),
        throwsA(
          isA<json_rpc.RpcException>().having(
            (e) => RpcError.fromException(e).code,
            'code',
            ConduitErrorCodes.sessionExpired,
          ),
        ),
      );
      expect(bench.orchard.mentions(bench.harbour), hasLength(before));

      final (_, onItsOwn) = change(own);
      await window.sendRequest(method, onItsOwn);
      expect(
        bench.orchard.mentions(bench.harbour).length,
        greaterThan(before),
      );
    });
  }

  test('a delete that names no connection is refused', () async {
    final bench = await _Bench.start();
    final window = await windowClientOver(
      EventBus(),
      () => CoreServices(hermes: bench.hermes),
    );
    final before = bench.harbour.mentions(bench.orchard).length;
    await expectLater(
      window.sendRequest(
        ConduitMethods.hermesDeleteSession,
        const HermesSessionRef(id: _session).toJson(),
      ),
      throwsA(isA<json_rpc.RpcException>()),
    );
    expect(bench.harbour.mentions(bench.orchard), hasLength(before));
  });

  test('a chat left behind comes on screen again, and its work is followed: '
      'the connection in use is not asked about it', () async {
    final bench = await _Bench.start();
    await bench.use(bench.orchard);
    await bench.hermes.sessions();
    bench.hermes.setShown('window/quickAsk', _chat);
    await pumpEventQueue();
    final cards = HermesCardsService(
      bench.container,
      EventBus(),
      hold: bench.turns.holdScope,
      release: bench.turns.releaseScope,
      connection: bench.hermes.connection,
    );
    await cards.watch('w', const HermesWorkWatch(chatId: _chat));
    await pumpEventQueue();
    expect(bench.orchard.mentions(bench.harbour), isEmpty);
  });

  for (final renewed in [false, true]) {
    test('a chat is still known as left behind when its client was rebuilt '
        'before${renewed ? ', for a new token' : ''}', () async {
      final bench = await _Bench.start();
      if (renewed) {
        await bench.renewHarbour();
      } else {
        await bench.admin.setEnabled(false);
        await bench.admin.setEnabled(true);
      }
      await bench.use(bench.orchard);
      expect(await bench.shown(), ['Harbour question', 'Harbour answer']);
      expect(bench.orchard.mentions(bench.harbour), isEmpty);
    });
  }

  test('an answer a restore may have taken off is not read aloud either, once '
      'the chat was not read again', () async {
    final bench = await _Bench.start();
    final last = (await bench.chats.get(_chat))!.messages.last.id;
    await bench.turns.holdScope(_chat);
    addTearDown(() => bench.turns.releaseScope(_chat));
    bench.harbour.fake
      ..answers['rollback.restore'] = ((_) => {
        'success': true,
        'history_removed': 2,
      })
      ..rest['GET /api/sessions/$_session/messages'] = (_, _) => (
        500,
        {'detail': 'Synthetic failure'},
      );
    final restored = await bench.turns.restoreHermesCheckpoint(
      HermesCheckpointRef(
        chatId: _chat,
        hash: 'b2c3d4e5f6a7',
        connection: bench.hermes.connection.current,
      ),
    );
    expect(restored.refreshed, isFalse);
    await bench.use(bench.orchard);
    final stale = throwsA(
      isA<RpcError>().having((e) => e.args['reason'], 'reason', 'staleNotRead'),
    );
    await expectLater(bench.chats.get(_chat), stale);
    await expectLater(bench.chats.answerFor(_chat, last), stale);
  });

  for (final authority in [false, true]) {
    test('a gateway that ${authority ? 'no longer takes' : 'now takes'} the '
        'messages so far since the question gets nothing, and the next try '
        'asks again', () async {
      Map<String, Object?> ready(bool on) => {if (on) 'session_authority': true};
      final bench = await _Bench.start(orchardReady: ready(!authority));
      bench.accept = false;
      await bench.use(bench.orchard);
      final orchard = bench.orchard.fake;
      bench.whileAsked = () async {
        orchard.ready = ready(authority);
        await orchard.dropSockets();
        await pumpEventQueue();
      };
      final done = bench._finished.first;
      await bench.turns
          .send(
            SendTurn(chatId: _chat, text: 'And tomorrow', model: bench.model),
          )
          .then<void>((_) => done, onError: (Object _) => done.ignore());
      expect(orchard.paramsOf('session.create'), isEmpty);
      orchard.answers['session.create'] = (_) =>
          const FakeRpcRefusal(-32000, 'busy');
      await bench.send('And tomorrow').then((_) {}, onError: (Object _) {});
      expect(
        [for (final asked in bench.asked) asked['message']!.contains('without')],
        [!authority, authority],
      );
    });
  }

  test('a session the connection in use lists is its own', () async {
    final bench = await _Bench.start(listed: true);
    await bench.use(bench.orchard);
    expect(await bench.shown(), ['Orchard question', 'Orchard answer']);
    await bench.send('And tomorrow');
    expect(bench.asked, isEmpty);
    expect(bench.orchard.fake.paramsOf('prompt.submit'), hasLength(1));
    expect(bench.orchard.mentions(bench.harbour).join(), isNot(contains('Harbour')));
    // Its scope is gone, and nothing of it was read since the turn.
    expect(await bench.shown(), ['Orchard question', 'Orchard answer']);
    // Opened for another turn right after one, before it is read again.
    await bench.send('And on Sunday');
    await bench.send('And on Monday');
    expect(bench.asked, isEmpty);
    expect(bench.orchard.fake.paramsOf('prompt.submit'), hasLength(3));
    expect(bench.harbour.fake.paramsOf('prompt.submit'), isEmpty);
  });

  test('a turn whose transcript was never read is its connection\'s, also '
      'once the client is rebuilt', () async {
    final bench = await _Bench.start(listed: true);
    await bench.use(bench.orchard);
    await bench.send('And tomorrow');
    await bench.admin.setEnabled(false);
    await bench.admin.setEnabled(true);
    await bench.send('And on Sunday');
    expect(bench.asked, isEmpty);
    expect(bench.orchard.fake.paramsOf('prompt.submit'), hasLength(2));
    expect(bench.harbour.fake.paramsOf('prompt.submit'), isEmpty);
  });

  test('a turn that ends after the switch is filed under the connection it '
      'ran on', () async {
    final bench = await _Bench.start();
    final submitted = Completer<void>();
    bench.harbour.fake.answers['prompt.submit'] = (_) {
      submitted.complete();
      return {'status': 'streaming'};
    };
    final done = bench._finished.first;
    final sending = bench.turns.send(
      SendTurn(chatId: _chat, text: 'And tomorrow', model: bench.model),
    );
    await submitted.future;
    await bench.use(bench.orchard);
    await sending;
    await done;
    await pumpEventQueue();
    expect(await bench.shown(), contains('And tomorrow'));
    bench.orchard.listed = true;
    bench.hermes.announceSessions();
    expect(await bench.shown(), ['Orchard question', 'Orchard answer']);
    expect(bench.orchard.mentions(bench.harbour).join(), isNot(contains('Harbour')));
  });

  for (final (authority, madeHere, regenerates, ends) in [
    for (final authority in [false, true])
      for (final madeHere in [false, true])
        for (final regenerates in [false, if (!madeHere) true])
          for (final ends in _Ends.values)
            (authority, madeHere, regenerates, ends),
  ]) {
    test('an answer that a switch leaves, and that ends ${ends.when}, is whole in its '
        'window on the way back'
        '${madeHere ? ', in a chat begun here' : ''}'
        '${regenerates ? ', asked again' : ''}${authority ? ', over a session authority' : ''}',
        () async {
      final bench = await _Bench.start();
      // As in the app.
      TurnsService.lingerAfterTurn = const Duration(minutes: 1);
      final harbour = bench.harbour;
      final fake = harbour.fake;
      final session = madeHere ? 'new-Harbour' : _session;
      final chat = 'local:hermes_$session';
      final runtime = madeHere ? 'rt-new-Harbour' : 'rt-stored-1';
      var running = false;
      var seq = 0;
      void tell(String type, Map<String, Object?> payload) => fake.frame({
        'type': type,
        'session_id': runtime,
        'payload': payload,
        if (authority) ...{
          'seq': ++seq,
          'replay_epoch': 'epoch-1',
          'admission_id': 'adm-1',
        },
      });
      if (authority) fake.ready = {'session_authority': true, 'replay_epoch': 'epoch-1'};
      final arrived = Completer<void>();
      Completer<void>? taken;
      fake.answers['session.resume'] = (_) async {
        if (taken case final held?) {
          if (!arrived.isCompleted) arrived.complete();
          await held.future;
        }
        return {
        'session_id': runtime,
        'stored_session_id': session,
        'running': running,
        if (authority) ...{
          'authority_epoch': 1,
          'replay_epoch': 'epoch-1',
          'last_sequence': seq,
          'subscription_id': 'sub-1',
          'revision': 3,
          'execution_generation': 2,
          'pending': [
            if (running)
              {
                'admission_id': 'adm-1',
                'sequence': 1,
                'status': 'started',
                'outcome': null,
                'input_id': 'sub',
                'text': 'Harbour question',
                'controls': const <String>[],
                'steering': false,
              },
          ],
          'prompts': const <Object?>[],
          'info': {'desktop_protocol': 'hermes-gateway-v1'},
        } else
          'info': {'desktop_contract': 8, 'running': running},
        };
      };
      fake.answers['prompt.receipt'] = (_) => {
        'status': running ? 'started' : 'terminal',
        'outcome': 'completed',
        'admission_id': 'adm-1',
      };
      await bench.use(bench.orchard);
      await bench.use(harbour);
      if (madeHere) {
        if (authority) {
          fake.answers['session.create'] = (_) => {
            'session_id': runtime,
            'stored_session_id': session,
            'authority_epoch': 1,
            'replay_epoch': 'epoch-1',
            'last_sequence': 0,
            'subscription_id': 'sub-1',
            'revision': 1,
            'execution_generation': 1,
            'pending': const <Object?>[],
            'prompts': const <Object?>[],
            'info': {'desktop_protocol': 'hermes-gateway-v1'},
          };
        }
        fake.rest['GET /api/sessions/$session/messages'] = (uri, _) => (
          200,
          {'messages': uri.queryParameters['offset'] == '0' ? harbour.rows : <Object?>[]},
        );
        fake.answers['prompt.submit'] = (_) {
          scheduleMicrotask(() {
            tell('message.start', {});
            tell('message.complete', {'text': 'Harbour answer'});
            tell('session.info', {'running': false});
          });
          return authority
              ? {'admission_id': 'adm-1', 'status': 'started'}
              : {'status': 'streaming'};
        };
        final done = bench._finished.first;
        final made = await bench.turns.send(
          SendTurn(text: 'Harbour question', model: bench.model),
        );
        await done;
        expect(made.chatId, chat);
        seq = 0;
      }
      Future<List<String>> shown() async => [
        for (final it in (await bench.chats.get(chat))!.messages) it.content,
      ];
      subscribeWindow(bench.events, bench.turns, 'window', [chat]);
      final cards = HermesCardsService(
        bench.container,
        bench.events,
        hold: bench.turns.holdScope,
        release: bench.turns.releaseScope,
      );
      addTearDown(cards.dispose);
      await cards.watch('window', HermesWorkWatch(chatId: chat));
      final written = Completer<void>();
      fake.answers['prompt.submit'] = (params) {
        running = true;
        harbour.rows = [
          if (!regenerates) ...harbour.rows,
          {'id': 3, 'role': 'user', 'content': params['text']},
        ];
        scheduleMicrotask(() {
          tell('message.start', {});
          // Asked again, it is left before its first word.
          if (!regenerates) tell('message.delta', {'text': 'It will '});
          written.complete();
        });
        return authority
            ? {'admission_id': 'adm-1', 'status': 'started'}
            : {'status': 'streaming'};
      };
      final before = (await bench.chats.get(chat))!.messages;
      (regenerates
              ? bench.turns.regenerate(
                  RegenerateTurn(
                    chatId: chat,
                    messageId: before.last.id,
                    model: bench.model,
                  ),
                )
              : bench.turns.send(
                  SendTurn(chatId: chat, text: 'And tomorrow', model: bench.model),
                ))
          .ignore();
      await written.future;
      await pumpEventQueue();
      final left = await shown();
      await bench.use(bench.orchard);
      // The other one tells of a session of this id, which it has as well. That is no
      // news of this chat.
      final other = bench.container.read(hermesApiServiceProvider)!
          as HermesDesktopApiService;
      final told = other.sessionNews.first;
      await other.pendingDecisionsForSession(session);
      bench.orchard.fake.event('rt-$session', 'session.info', {'running': true});
      bench.orchard.fake.event('rt-$session', 'session.info', {'running': false});
      await told;
      // Whatever that has read is asked for by the time this is answered.
      await bench.hermes.sessions();
      expect(
        bench.orchard.fake.restCalls.map((call) => call.$2.path),
        isNot(contains(contains('$session/messages'))),
      );
      expect((await shown()).length, left.length);
      tell('message.delta', {'text': 'rain '});
      void end() {
        running = false;
        harbour.rows = [
          ...harbour.rows,
          {'id': 4, 'role': 'assistant', 'content': 'It will rain all day.'},
        ];
        tell('message.complete', {'text': 'It will rain all day.'});
        tell('session.info', {'running': false});
      }

      if (ends == _Ends.meanwhile) end();
      if (ends == _Ends.asItIsTakenUp) taken = Completer();
      /// Looks with each event the window hears, and waits for no clock.
      Future<void> until(FutureOr<bool> Function() ok) async {
        final news = StreamController<void>.broadcast();
        final untap = bench.events.tap((_, _, _) => news.add(null));
        try {
          while (true) {
            final next = news.stream.first..ignore();
            if (await ok()) return;
            await next;
          }
        } finally {
          untap();
          await news.close();
        }
      }

      await bench.use(harbour);
      if (ends == _Ends.asItIsTakenUp) {
        await arrived.future;
        end();
        taken!.complete();
      }
      if (ends == _Ends.later) {
        await until(() => bench.turns.isRunning(chat));
        tell('message.delta', {'text': 'all day.'});
        end();
      }
      await until(
        () async => (await shown()).last == 'It will rain all day.',
      );
      expect(bench.turns.isRunning(chat), isFalse);
      expect(
        fake.calls.map((call) => call.$1),
        isNot(anyOf(contains('session.interrupt'), contains('prompt.cancel'))),
      );
    });
  }

  for (final (removed, authority, how) in [
    for (final removed in [false, true]) ...[
      (removed, false, 'the messages so far go to the new session'),
      (
        removed,
        true,
        'the question says that the messages so far do not go along',
      ),
    ],
  ]) {
    test('${removed ? 'its connection removed, going on with' : 'kept on'} a '
        'gateway ${authority ? 'with' : 'without'} a session '
        'authority, $how', () async {
      final bench = await _Bench.start(
        orchardReady: {if (authority) 'session_authority': true},
      );
      // A no to the switch, a yes to going on without the connection.
      bench.accept = removed;
      await bench.use(bench.orchard);
      if (removed) await bench.remove(bench.harbour);
      if (authority) {
        // Only what was asked and made is of interest here.
        bench.orchard.fake.answers['session.create'] = (_) =>
            const FakeRpcRefusal(-32000, 'busy');
      }
      await bench.send('And tomorrow');
      final message = bench.asked.single['message']!;
      expect(message.contains('without the chat'), authority);
      expect(message.contains('are sent to Orchard'), removed && !authority);
      final created = bench.orchard.fake.paramsOf('session.create').single;
      expect(
        created['messages'],
        authority
            ? isNull
            : [
                {'role': 'user', 'content': 'Harbour question'},
                {'role': 'assistant', 'content': 'Harbour answer'},
              ],
      );
      expect('${bench.orchard.fake.calls}', isNot(contains(_session)));
      expect(bench.harbour.fake.paramsOf('prompt.submit'), isEmpty);
    });
  }
}
