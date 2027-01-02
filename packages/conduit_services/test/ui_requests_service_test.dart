@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';

import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart'
    show HermesHeldModelSwitch;
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:fake_async/fake_async.dart';
import 'package:json_rpc_2/json_rpc_2.dart' as json_rpc;
import 'package:stream_channel/stream_channel.dart';
import 'package:test/test.dart';

/// The broker between the core's questions and whichever window answers.
///
/// Nearly every rule here is about the case where nobody answers. The
/// conservative choice has to win in all of them, or a tool can run because
/// a window happened to be closed.
void main() {
  late EventBus events;
  late List<EventEnvelope> seen;
  late UiRequestsService broker;

  setUp(() {
    events = EventBus();
    seen = <EventEnvelope>[];
    broker = UiRequestsService(
      events,
      promptTimeout: const Duration(milliseconds: 50),
    );
  });

  void openWindow([String id = 'w1']) => events.attach(id, seen.add);

  UiRequest lastRequest() => UiRequest.fromJson(
    seen.lastWhere((e) => e.event == ConduitEvents.uiRequest).payload,
  );

  test('with no window open, a confirmation is declined at once', () async {
    // Waiting would hang the turn on a question nobody can see.
    expect(await broker.confirm(title: 'Run tool?'), isFalse);
  });

  test('with no window open, a prompt answers nothing', () async {
    expect(await broker.promptForText(title: 'Name?'), isNull);
  });

  test('a request names its chat by the id of today, for a window that '
      'connects later and in a question asked under the old one', () => fakeAsync((time) {
    openWindow();
    unawaited(broker.confirm(title: 'Switch?', chatId: 'local:1'));
    unawaited(broker.confirm(title: 'Another chat?', chatId: 'chat-b'));
    void moves(String from, String to) => events.emit(
      ConduitEventSpecs.routeRemap,
      RouteRemap(fromId: from, toId: to),
    );
    moves('local:1', 'local:2');
    moves('local:2', 'c42');
    List<Object?> waiting() => [
      for (final request in broker.pending) request.detail['chatId'],
    ];
    expect(waiting(), ['c42', 'chat-b']);
    // Put again by who still knows it under the first id.
    final first = broker.pending.first;
    final detail = {...first.detail, 'chatId': 'local:1'};
    expect(broker.refresh(first.requestId, detail), isFalse);
    expect(broker.refresh(first.requestId, {...detail, 'more': 1}), isTrue);
    expect(lastRequest().detail['chatId'], 'c42');
    expect(waiting(), ['c42', 'chat-b']);
    unawaited(broker.promptForText(title: 'Which one?', chatId: 'local:1'));
    expect(lastRequest().detail['chatId'], 'c42');
    expect(waiting(), ['c42', 'chat-b', 'c42']);
    // Back under an id it had before.
    moves('c42', 'local:1');
    expect(waiting(), ['local:1', 'chat-b', 'local:1']);
    // The prompt's own time runs out here.
    time.elapse(const Duration(seconds: 1));
    expect(waiting(), ['local:1', 'chat-b']);
  }));

  // Any question, of whichever feature: the window rests the limit of the call
  // that asked it.
  test(
    'a call says that it waits for the answer',
    () => fakeAsync((time) {
      openWindow();
      final pipe = StreamChannelController<String>(sync: true);
      final server = json_rpc.Peer(pipe.local);
      registerSpecMethod(server, ConduitMethodSpecs.systemPing, (_) async {
        // As a send does: after other work of its own.
        await Future<void>.delayed(const Duration(seconds: 1));
        final yes = await broker.confirm(title: 'Switch to Orchard?');
        return PongResult(uptimeMs: yes ? 1 : 0, serverTimeMs: 2);
      });
      unawaited(server.listen());
      final frames = <Map<String, dynamic>>[];
      pipe.foreign.stream.listen(
        (text) => frames.add(jsonDecode(text) as Map<String, dynamic>),
      );
      pipe.foreign.sink.add(
        jsonEncode({
          'jsonrpc': '2.0',
          'id': 1,
          'method': ConduitMethodSpecs.systemPing.name,
          'params': {kWaitToken: 1},
        }),
      );
      time.flushMicrotasks();
      expect(frames, isEmpty);
      time.elapse(const Duration(seconds: 1));
      expect(
        [for (final frame in frames) frame['params']],
        [
          {kWaitToken: 1, 'waits': true},
        ],
      );

      broker.respond(
        UiResponse(requestId: lastRequest().requestId, choice: 'allow'),
      );
      time.flushMicrotasks();
      expect(
        [for (final frame in frames.skip(1)) frame['params']],
        [
          {kWaitToken: 1, 'waits': false},
          null,
        ],
      );
      expect((frames.last['result'] as Map)['uptimeMs'], 1);
      // In the fake zone, where it was opened.
      unawaited(server.close());
      time.flushMicrotasks();
    }),
  );

  test('a confirmation goes to the windows and waits for them', () async {
    openWindow();
    final answer = broker.confirm(title: 'Run tool?', message: 'rm -rf');
    await pumpEventQueue();

    final request = lastRequest();
    expect(request.kind, UiRequestKind.confirm);
    expect(request.messageArgs['message'], 'rm -rf');
    // No timeout: an unanswered approval stays unanswered.
    expect(request.timeoutMs, isNull);

    expect(
      broker.respond(UiResponse(requestId: request.requestId, choice: 'allow')),
      isTrue,
    );
    expect(await answer, isTrue);
  });

  test('anything but allow is a decline', () async {
    openWindow();
    final answer = broker.confirm(title: 'Run tool?');
    await pumpEventQueue();
    broker.respond(UiResponse(requestId: lastRequest().requestId, choice: 'x'));
    expect(await answer, isFalse);
  });

  test('the first answer wins, and the others hear it is settled', () async {
    openWindow('w1');
    openWindow('w2');
    final answer = broker.confirm(title: 'Run tool?');
    await pumpEventQueue();
    final id = lastRequest().requestId;

    expect(broker.respond(UiResponse(requestId: id, choice: 'allow')), isTrue);
    expect(broker.respond(UiResponse(requestId: id, choice: 'deny')), isFalse);
    expect(await answer, isTrue);
    expect(
      seen
          .where((e) => e.event == ConduitEvents.uiSettled)
          .map((e) => e.payload['requestId']),
      contains(id),
    );
  });

  test(
    'the last window closing settles what is waiting, as a decline',
    () async {
      openWindow();
      final answer = broker.confirm(title: 'Run tool?');
      await pumpEventQueue();

      events.detach('w1');
      broker.onWindowsChanged();

      expect(await answer, isFalse);
      expect(broker.pending, isEmpty);
    },
  );

  test('a prompt times out to nothing rather than hanging', () async {
    openWindow();
    expect(await broker.promptForText(title: 'Name?'), isNull);
    expect(broker.pending, isEmpty);
  });

  test(
    'a prompt answer comes back unchanged, and an empty one is nothing',
    () async {
      openWindow();
      var answer = broker.promptForText(title: 'Name?');
      await pumpEventQueue();
      // Plain text is the default, so the request leaves the type out.
      expect(lastRequest().inputType, isNull);
      expect(lastRequest().options, isNull);
      broker.respond(
        UiResponse(
          requestId: lastRequest().requestId,
          choice: 'allow',
          text: '  Ada  ',
        ),
      );
      expect(await answer, '  Ada  ');

      answer = broker.promptForText(title: 'Name?');
      await pumpEventQueue();
      broker.respond(
        UiResponse(
          requestId: lastRequest().requestId,
          choice: 'allow',
          text: '',
        ),
      );
      expect(await answer, isNull);
    },
  );

  test(
    'a text prompt names its chat, and goes when nobody waits for it',
    () async {
      openWindow();
      final ended = Completer<void>();
      final answer = broker.promptForText(
        title: 'Which berth?',
        chatId: 'chat-1',
        until: ended.future,
      );
      await pumpEventQueue();
      expect(lastRequest().detail, {'chatId': 'chat-1'});
      ended.complete();
      expect(await answer, isNull);
      expect(broker.pending, isEmpty);
      expect(
        broker.respond(
          UiResponse(
            requestId: lastRequest().requestId,
            choice: 'allow',
            text: 'North',
          ),
        ),
        isFalse,
      );
    },
  );

  test('a password prompt says so, and keeps its spaces', () async {
    openWindow();
    final answer = broker.promptForText(
      title: 'Passphrase?',
      inputType: UiTextInputType.password,
    );
    await pumpEventQueue();
    expect(lastRequest().inputType, UiInputType.password);
    expect(lastRequest().options, isNull);
    broker.respond(
      UiResponse(
        requestId: lastRequest().requestId,
        choice: 'allow',
        text: ' open sesame ',
      ),
    );
    expect(await answer, ' open sesame ');
  });

  test(
    'a select prompt carries its options and takes only one of them',
    () async {
      openWindow();
      const options = <UiSelectOption>[
        UiSelectOption(value: 'eu', label: 'Europe'),
        UiSelectOption(value: 'us', label: 'United States'),
      ];
      var answer = broker.promptForText(
        title: 'Region?',
        inputType: UiTextInputType.select,
        options: options,
      );
      await pumpEventQueue();
      expect(lastRequest().inputType, UiInputType.select);
      expect(lastRequest().options, const <UiInputOption>[
        UiInputOption(value: 'eu', label: 'Europe'),
        UiInputOption(value: 'us', label: 'United States'),
      ]);
      broker.respond(
        UiResponse(
          requestId: lastRequest().requestId,
          choice: 'allow',
          text: 'us',
        ),
      );
      expect(await answer, 'us');

      answer = broker.promptForText(
        title: 'Region?',
        inputType: UiTextInputType.select,
        options: options,
      );
      await pumpEventQueue();
      broker.respond(
        UiResponse(
          requestId: lastRequest().requestId,
          choice: 'allow',
          text: 'mars',
        ),
      );
      expect(await answer, isNull);
    },
  );

  test('a window that opens later still sees what is waiting', () async {
    openWindow();
    unawaited(broker.confirm(title: 'Run tool?'));
    await pumpEventQueue();
    expect(broker.pending.single.messageArgs['title'], 'Run tool?');
  });

  group('an approval in the app\'s own open chat', () {
    test('names its chat, waits with no window there and after the last one '
        'goes, and only a window answers it', () async {
      final until = Completer<void>();
      final mcp = broker.askAppMcpApproval(
        chatId: 'chat-kiln',
        serverName: 'Kiln',
        toolName: 'fire',
        argumentsJson: '{}',
        until: until.future,
      );
      await pumpEventQueue();
      // Asked before any window: held for the first one to connect.
      final request = broker.pending.single;
      expect(request.kind, UiRequestKind.mcpApproval);
      expect(request.detail['chatId'], 'chat-kiln');
      expect(request.timeoutMs, isNull);

      openWindow();
      events.detach('w1');
      broker.onWindowsChanged();
      expect(broker.pending.single.requestId, request.requestId);

      expect(
        broker.respond(
          UiResponse(requestId: request.requestId, choice: 'allowSession'),
        ),
        isTrue,
      );
      expect(await mcp, 'allowSession');
    });

    test('goes, unanswered, once its chat no longer holds it', () async {
      openWindow();
      final until = Completer<void>();
      final hermes = broker.askAppHermesApproval(
        chatId: 'chat-kiln',
        summary: 'rm -r build',
        choices: const <String>['once', 'session', 'deny'],
        until: until.future,
      );
      await pumpEventQueue();
      final request = lastRequest();
      expect(request.kind, UiRequestKind.hermesDecision);
      expect(request.detail['chatId'], 'chat-kiln');
      expect(request.detail['choices'], <String>['once', 'session', 'deny']);
      // A command: no folder's or site's kind or access.
      expect(request.detail.containsKey('approvalKind'), isFalse);
      expect(request.detail.containsKey('access'), isFalse);

      until.complete();

      expect(await hermes, isNull);
      expect(broker.pending, isEmpty);
      expect(
        seen.where((e) => e.event == ConduitEvents.uiSettled).single.payload,
        <String, dynamic>{'requestId': request.requestId},
      );
      expect(
        broker.respond(
          UiResponse(requestId: request.requestId, choice: 'once'),
        ),
        isFalse,
      );
    });

    test('with no choices offered, is put with none and still takes Approve '
        '(once) and Deny', () async {
      openWindow();
      for (final choice in <String>['once', 'deny']) {
        final hermes = broker.askAppHermesApproval(
          chatId: 'chat-kiln',
          summary: 'rm -r build',
          choices: const <String>[],
          until: Completer<void>().future,
        );
        await pumpEventQueue();
        final request = lastRequest();
        expect(request.detail['choices'], isEmpty);
        expect(
          broker.respond(
            UiResponse(requestId: request.requestId, choice: choice),
          ),
          isTrue,
        );
        expect(await hermes, choice);
      }
    });

    test('beside a scope\'s approvals: Hermes\'s waits for a window too, an MCP '
        'tool\'s takes its default when the last one goes; a site and a folder '
        'carry their kind and access to either card', () async {
      openWindow();
      final app = broker.askAppHermesApproval(
        chatId: 'chat-kiln',
        summary: 'docs.example.test',
        choices: const <String>['once', 'always', 'deny'],
        approvalKind: 'network',
        until: Completer<void>().future,
      );
      final scopeHermes = broker.askHermesApproval(
        summary: '/srv/kiln',
        summaryHidden: 4321,
        summaryPartHidden: true,
        choices: const <String>['once', 'deny'],
        approvalKind: 'access',
        access: 'read_write',
      );
      final scopeMcp = broker.askMcpApproval(
        serverName: 'Kiln',
        toolName: 'fire',
        argumentsJson: '{}',
      );
      await pumpEventQueue();
      final asked = broker.pending;
      expect(asked[0].detail['approvalKind'], 'network');
      expect(asked[0].detail.containsKey('access'), isFalse);
      expect(asked[0].detail.containsKey('summaryHidden'), isFalse);
      expect(asked[0].detail.containsKey('summaryPartHidden'), isFalse);
      expect(asked[1].detail['approvalKind'], 'access');
      expect(asked[1].detail['access'], 'read_write');
      expect(asked[1].detail['summaryHidden'], 4321);
      expect(asked[1].detail['summaryPartHidden'], isTrue);

      events.detach('w1');
      broker.onWindowsChanged();

      expect(await scopeMcp, 'deny');
      expect(broker.pending, [asked[0], asked[1]]);
      broker.respond(
        UiResponse(requestId: asked[1].requestId, choice: 'once'),
      );
      expect(await scopeHermes, 'once');
      unawaited(app);
    });
  });

  group('a Hermes model switch', () {
    // On fake time: the prompt waits five minutes, as in the app.
    UiRequestsService patient() =>
        UiRequestsService(events, promptTimeout: const Duration(minutes: 5));

    test('is its chat\'s question, with the model and Hermes\' reason: '
        'switch or keep', () {
      fakeAsync((async) {
        final broker = patient();
        openWindow();
        bool? switched;
        broker
            .askHermesModelSwitch(
              model: 'Heron Large',
              chatId: 'local:hermes_s-1',
              reason: 'Heron Large costs more per message.',
            )
            .then((v) => switched = v);
        final request = lastRequest();
        expect(request.kind, UiRequestKind.hermesModelSwitch);
        expect(request.messageCode, 'hermes.modelSwitch');
        expect(request.messageArgs, <String, String>{
          'model': 'Heron Large',
          'reason': 'Heron Large costs more per message.',
        });
        expect(request.detail, <String, dynamic>{'chatId': 'local:hermes_s-1'});
        expect(request.defaultChoice, 'cancel');
        expect(request.timeoutMs, isNotNull);
        broker.respond(
          UiResponse(requestId: request.requestId, choice: 'allow'),
        );
        async.flushMicrotasks();
        expect(switched, isTrue);

        bool? kept = true;
        broker
            .askHermesModelSwitch(
              model: 'Heron Large',
              chatId: 'local:hermes_s-1',
            )
            .then((v) => kept = v);
        expect(lastRequest().messageArgs.containsKey('reason'), isFalse);
        broker.respond(
          UiResponse(requestId: lastRequest().requestId, choice: 'deny'),
        );
        async.flushMicrotasks();
        expect(kept, isFalse);
      });
    });

    test('nobody to ask, no answer in time, or a stopped send refuses it', () {
      fakeAsync((async) {
        final broker = patient();
        final answers = <bool?>[];
        void ask({Future<void>? until}) => broker
            .askHermesModelSwitch(
              model: 'Heron Large',
              chatId: 'local:hermes_s-1',
              until: until,
            )
            .then(answers.add);

        ask();
        async.flushMicrotasks();
        expect(answers, <bool?>[null], reason: 'asked with no window open');

        openWindow();
        ask();
        async.elapse(const Duration(minutes: 4));
        expect(answers, hasLength(1), reason: 'gave up before its time');
        async.elapse(const Duration(minutes: 2));
        expect(answers, <bool?>[null, null]);

        final stop = Completer<void>();
        ask(until: stop.future);
        async.flushMicrotasks();
        expect(broker.pending, hasLength(1));
        stop.complete();
        async.flushMicrotasks();
        expect(answers, <bool?>[null, null, null]);
        expect(broker.pending, isEmpty, reason: 'the card stayed up');
      });
    });

    test('the core\'s port asks it as the question of the chat holding the '
        'session, and only then', () {
      fakeAsync((async) {
        final broker = patient();
        final port = DaemonUiRequestPort();
        const held = HermesHeldModelSwitch(
          model: 'Heron Large',
          sessionId: 's-1',
        );
        final answers = <bool?>[];
        port.confirmHermesModelSwitch(held).then(answers.add);
        async.flushMicrotasks();
        port.attach(broker);
        openWindow();
        // No chat holds the session: nothing is asked, the switch refused.
        port.confirmHermesModelSwitch(held).then(answers.add);
        async.flushMicrotasks();
        expect(answers, <bool?>[null, null]);
        expect(seen.where((e) => e.event == ConduitEvents.uiRequest), isEmpty);

        port.hermesChatOf = (session) =>
            session == 's-1' ? 'local:hermes_s-1' : null;
        port.confirmHermesModelSwitch(held).then(answers.add);
        expect(lastRequest().detail['chatId'], 'local:hermes_s-1');
        broker.respond(
          UiResponse(requestId: lastRequest().requestId, choice: 'deny'),
        );
        async.flushMicrotasks();
        expect(answers.last, isFalse);
      });
    });
  });
}
