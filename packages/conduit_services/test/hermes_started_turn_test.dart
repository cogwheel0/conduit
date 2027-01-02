@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/hermes/providers/hermes_is_here.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart'
    show hermesApiServiceProvider;
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show kHermesCanonicalGatewayProtocol;
import 'package:conduit_core/features/push/providers/push_providers.dart'
    show hermesSessionWatchWithoutPush;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_hermes_gateway.dart';
import 'support/window.dart';

const _chat = 'local:hermes_stored-1';
const _words = 'Which ferry goes first?';

/// Whether Hermes runs on this computer.
final _here = NotifierProvider<_Here, bool>(_Here.new);

final class _Here extends Notifier<bool> {
  @override
  bool build() => true;

  void leave() => state = false;
}

/// A turn that Hermes begins by itself in a chat that a window shows: a message that
/// waited in its queue, or another device's.
void main() {
  late FakeHermesGateway gateway;
  late TurnsService turns;
  late EventBus events;
  late HermesDesktopApiService Function() service;
  late ChatsService chats;
  late List<(String, Map<String, dynamic>)> told;
  late StreamController<(String, Map<String, dynamic>)> arrivals;
  late Future<void> Function() quit;
  late void Function() moves;
  late Future<void> Function(String address) switchesTo;
  var seq = 0;

  void frame(
    String type, {
    Map<String, Object?> payload = const {},
    String? admission = 'adm-1',
  }) => gateway.frame({
    'type': type,
    'session_id': 'stored-1',
    'payload': payload,
    'replay_epoch': 'epoch-1',
    'admission_id': ?admission,
    'seq': ++seq,
  });

  Map<String, Object?> row(String status, String input) => {
    'admission_id': 'adm-1',
    'sequence': 2,
    'status': status,
    'outcome': null,
    'input_id': input,
    'text': _words,
    'controls': const <String>[],
    'steering': false,
  };

  Future<Map<String, dynamic>> event(
    String name, [
    bool Function(Map<String, dynamic> payload)? where,
  ]) async {
    bool wanted((String, Map<String, dynamic>) it) =>
        it.$1 == name && (where?.call(it.$2) ?? true);
    for (final it in told) {
      if (wanted(it)) return it.$2;
    }
    return (await arrivals.stream.firstWhere(wanted)).$2;
  }

  setUp(() async {
    seq = 0;
    told = [];
    arrivals = StreamController.broadcast();
    addTearDown(arrivals.close);
    final temporary = Directory.systemTemp.createTempSync('hermes-began');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(
      temporary,
      overrides: [
        ...hermesSessionWatchWithoutPush(),
        hermesIsHereProvider.overrideWith((ref) => ref.watch(_here)),
      ],
    );
    moves = () => runtime.container.read(_here.notifier).leave();
    addTearDown(runtime.dispose);
    gateway = await FakeHermesGateway.start();
    addTearDown(gateway.close);
    gateway.ready = {'session_authority': true};
    gateway.answers['session.resume'] = (_) => {
      'session_id': 'stored-1',
      'stored_session_id': 'stored-1',
      'messages': const <Object?>[],
      'message_count': 0,
      'running': false,
      'authority_epoch': 1,
      'replay_epoch': 'epoch-1',
      'last_sequence': 0,
      'subscription_id': 'sub-1',
      'revision': 3,
      'execution_generation': 2,
      'pending': const <Object?>[],
      'prompts': const <Object?>[],
      'info': {'desktop_protocol': kHermesCanonicalGatewayProtocol},
    };
    events = EventBus();
    final container = runtime.container;
    service = () =>
        container.read(hermesApiServiceProvider)! as HermesDesktopApiService;
    final hermes = HermesService(container, events: events);
    turns = TurnsService(container, events, hermes: hermes);
    chats = ChatsService(container, events: events, hermes: hermes)
      ..turns = turns;
    final cards = HermesCardsService(
      container,
      events,
      hold: turns.holdScope,
      release: turns.releaseScope,
    );
    quit = () async {
      cards.dispose();
      await turns.dispose();
    };
    addTearDown(quit);
    await hermes.saveSettings(
      HermesSettingsEdit(
        baseUrl: gateway.baseUrl,
        mode: 'desktop',
        legacyToken: 'token',
      ),
    );
    final admin = HermesAdminService(container, hermes: hermes);
    addTearDown(admin.dispose);
    switchesTo = (address) async {
      final saved = await admin.saveConnection(
        HermesConnectionEdit(
          name: 'Quay',
          baseUrl: address,
          mode: 'desktop',
          legacyToken: 'token',
        ),
      );
      await admin.activate(saved.savedId!);
      await pumpEventQueue();
    };
    events.attach('window', (envelope) {
      final it = (envelope.event, envelope.payload);
      told.add(it);
      if (!arrivals.isClosed) arrivals.add(it);
    });
    subscribeWindow(events, turns, 'window', [_chat]);
    await cards.watch('window', const HermesWorkWatch(chatId: _chat));
  });

  void begins([String input = 'theirs']) {
    frame(
      'session.info',
      admission: null,
      payload: {'running': false, 'pending': [row('queued', input)]},
    );
    frame('message.start');
    frame(
      'session.info',
      payload: {'running': true, 'pending': [row('started', input)]},
    );
    frame('message.delta', payload: {'text': 'The one '});
  }

  test('is told to the window with its question, and its words as they come',
      () async {
    begins();
    final started = await event(ConduitEvents.turnStarted);
    check(started['queuedHere']).equals(false);
    check(started['chatId']).equals(_chat);
    check(turns.isRunning(_chat)).isTrue();
    // Its question was asked in no window: that reads the chat for it.
    await event(ConduitEvents.chatsChanged, (it) => it['chatId'] == _chat);
    final open = (await chats.get(_chat))!;
    check([for (final message in open.messages) message.role])
        .deepEquals(['user', 'assistant']);
    check(open.messages.first.content).equals(_words);
    check('${(await event(ConduitEvents.turnDelta))['text']}')
        .contains('The one');

    frame('message.delta', payload: {'text': 'at nine.'});
    frame('message.complete', payload: {'text': 'The one at nine.'});
    frame('session.info', payload: {'running': false, 'pending': <Object?>[]});
    final finished = await event(ConduitEvents.turnFinished);
    check(finished['messageId']).equals(started['messageId']);
    check(turns.isRunning(_chat)).isFalse();
    check((await chats.get(_chat))!.messages.last.content)
        .equals('The one at nine.');
  });

  test('to a message queued here is told as such, also to a window that comes later',
      () async {
    await service().queue('stored-1', _words);
    begins('${gateway.paramsOf('prompt.submit').single['submission_id']}');
    check((await event(ConduitEvents.turnStarted))['queuedHere']).equals(true);

    final later = <Map<String, dynamic>>[];
    events.attach('later', (envelope) {
      if (envelope.event == ConduitEvents.turnStarted) {
        later.add(envelope.payload);
      }
    });
    subscribeWindow(events, turns, 'later', [_chat]);
    check(later.single['queuedHere']).equals(true);
  });

  for (final switches in [false, true]) {
  test('is over, and a window that comes later hears where what it showed is '
      "${switches ? 'by its own connection, with another in use' : 'now'}",
      () async {
    begins();
    await event(ConduitEvents.turnDelta);
    final call = {
      'tool_id': 'call-1',
      'name': 'desktop_preview',
      'args': {'action': 'open', 'url': 'http://localhost:3000'},
    };
    frame('tool.start', payload: call);
    frame(
      'tool.complete',
      payload: {
        ...call,
        'result': '{"success": true, "url": "http://localhost:3000"}',
      },
    );
    frame('message.delta', payload: {'text': 'is on the board.'});
    frame('message.complete', payload: {'text': 'The one is on the board.'});
    frame('session.info', payload: {'running': false, 'pending': <Object?>[]});
    await event(ConduitEvents.turnFinished);

    String? toldTo(String window) {
      String? place;
      events.attach(window, (envelope) {
        if (envelope.event != ConduitEvents.turnBlocks) return;
        for (final block in TurnBlocks.fromJson(envelope.payload).blocks) {
          place = block.hermesShown?.single.place.name ?? place;
        }
      });
      subscribeWindow(events, turns, window, [_chat]);
      return place;
    }

    check(toldTo('later')).equals('web');
    if (switches) {
      // Its own Hermes still runs here, whichever is in use.
      await switchesTo('https://quay.example.com');
      moves();
      check(toldTo('last')).equals('web');
    } else {
      moves();
      check(toldTo('last')).equals('hermesComputer');
    }
  });
  }

  for (final stops in [true, false]) {
    test(stops ? 'is stopped by Stop' : 'goes on as the app quits', () async {
      final cancelled = Completer<void>();
      for (final method in ['prompt.cancel', 'session.interrupt']) {
        gateway.answers[method] = (_) {
          if (!cancelled.isCompleted) cancelled.complete();
          return const <String, Object?>{};
        };
      }
      begins();
      await event(ConduitEvents.turnDelta);
      if (stops) {
        await turns.stop(_chat);
        await event(ConduitEvents.turnFinished);
        await cancelled.future;
      } else {
        await quit();
        // Answered, it was heard after all that was sent before.
        await service().rpc.request<Object?>('gateway.ping');
      }
      check([
        for (final (method, params) in gateway.calls)
          if (method == 'prompt.cancel' || method == 'session.interrupt')
            params['admission_id'],
      ]).deepEquals([if (stops) 'adm-1']);
    });
  }
}
