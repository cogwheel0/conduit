@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/database/database_provider.dart'
    show openWebUiCertifiedDatabaseServerProvider;
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show defaultModelProvider, modelsProvider;
import 'package:conduit_core/sync/chat_locks.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/window.dart';

/// Comparisons as an Open WebUI server answers them on its socket, and what a
/// window hears of each answer's end.
void main() {
  /// A comparison of two models, asked and not answered yet: the answers
  /// [begun] have a word.
  Future<_Comparison> compare({List<int> begun = const [0, 1]}) async {
    final folder = Directory.systemTemp.createTempSync('comparison-socket');
    addTearDown(() => folder.deleteSync(recursive: true));
    final runtime = await startTestCore(folder);
    addTearDown(runtime.dispose);
    final owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    addTearDown(owui.close);
    owui
      ..role = 'admin'
      ..models = const ['heron', 'egret'];
    owui.chats.comparesByHand = true;
    final events = EventBus();
    final turns = TurnsService(runtime.container, events);
    addTearDown(turns.dispose);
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
    final account = (await accounts.list()).activeAccountId;
    final open = Completer<void>();
    runtime.container.listen<String?>(
      openWebUiCertifiedDatabaseServerProvider,
      (_, server) {
        if (server == account && !open.isCompleted) open.complete();
      },
      fireImmediately: true,
    );
    await open.future;
    await runtime.container.read(modelsProvider.future);
    // As a window's `models.current` does.
    await runtime.container.read(defaultModelProvider.future);

    final comparison = _Comparison(
      owui.chats,
      turns,
      runtime.container.read(chatLocksProvider),
    );
    events.attach('window', comparison.hear);
    final first = await turns.send(
      const SendTurn(model: 'heron', text: 'Good morning'),
    );
    subscribeWindow(events, turns, 'window', [first.chatId]);
    await comparison.heard(ConduitEvents.turnFinished);
    await turns.settled(first.chatId);
    comparison.events.clear();
    owui.chats.taskStarted = Completer<void>();
    final chatId = comparison.chatId = owui.chats.stored.keys.single;
    await turns.send(
      SendTurn(
        chatId: chatId,
        text: 'Which bird?',
        compareModels: const ['heron', 'egret'],
      ),
    );
    subscribeWindow(events, turns, 'window', [chatId]);
    await owui.chats.taskStarted.future;
    // Both are listened to once the words of each have come.
    for (final slot in begun) {
      await comparison.writes(slot);
    }
    return comparison;
  }

  for (final (what, output) in [
    ('without a tool', null),
    ('that used one', [_call('completed'), _result, _message('completed')]),
    ('whose last word is a tool\'s', [_call('completed'), _result]),
  ]) {
    test('a first answer $what ends by itself', () async {
      final c = await compare();
      c.say(0, {'done': true, 'content': 'A heron.', 'output': ?output});
      await c.heard(ConduitEvents.turnCompleted, slot: 0);
      expect(c.ended, [0]);
      c.say(1, {'done': true, 'content': 'An egret.'});
      await c.heard(ConduitEvents.turnFinished);
      expect(c.ended, [0, 1]);
    });
  }

  test('a first answer whose tool waits for the user ends once the server has '
      'gone on after it', () async {
    final c = await compare();
    c.say(0, {
      'done': false,
      'output': [_call('pending')],
    });
    await c.writes(1);
    expect(c.ended, isEmpty);
    await c.approve(0);
    for (final output in [
      [_call('in_progress')],
      [_call('completed'), _result],
      [_call('completed'), _result, _message('in_progress')],
    ]) {
      c.say(0, {'done': false, 'output': output});
      await c.writes(1);
      expect(c.ended, isEmpty, reason: '$output');
    }
    c.say(0, {
      'done': true,
      'output': [_call('completed'), _result, _message('completed')],
    });
    await c.heard(ConduitEvents.turnCompleted, slot: 0);
    expect(c.ended, [0]);
  });

  test('a first answer goes on when its tool was approved while a stop of it '
      'was on its way', () async {
    final c = await compare();
    c.say(0, {
      'done': false,
      'output': [_call('pending')],
    });
    await c.writes(1);
    final held = c.server.holdStop = Completer<void>();
    final stop = c.turns.stopAnswer(c.chatId, c.server.compared[0]);
    await c.approve(0);
    held.complete();
    expect(await stop, isFalse);
    c.say(0, {
      'done': false,
      'output': [_call('completed'), _result],
    });
    await c.writes(1);
    expect(c.ended, isEmpty);
  });

  test('a first answer goes on when its tool was approved while a stop of it '
      'was being stored', () async {
    final c = await compare();
    c.say(0, {
      'done': false,
      'output': [_call('pending')],
    });
    await c.writes(1);
    final stored = Completer<void>();
    final storing = c.locks.runExclusive(c.chatId, () => stored.future);
    final stop = c.turns.stopAnswer(c.chatId, c.server.compared[0]);
    await c.heard(ConduitEvents.turnCompleted, slot: 0);
    c.events.clear();
    await c.approve(0);
    stored.complete();
    await storing;
    expect(await stop, isTrue);
    c.say(0, {
      'done': false,
      'output': [_call('completed'), _result],
    });
    await c.writes(1);
    expect(c.ended, isEmpty);
  });

  for (final byServer in [false, true]) {
    test('a first answer stopped in the middle of a tool ends at once'
        '${byServer ? ', stopped elsewhere' : ''}', () async {
      final c = await compare();
      c.say(0, {
        'done': false,
        'output': [_call('in_progress')],
      });
      await c.writes(1);
      if (byServer) {
        c.server.cancel(c.chatId, c.server.compared[0], [_call('incomplete')]);
      } else {
        expect(
          await c.turns.stopAnswer(c.chatId, c.server.compared[0]),
          isTrue,
        );
      }
      await c.heard(ConduitEvents.turnCompleted, slot: 0);
      expect(c.ended, [0]);
      expect(c.turns.isRunning(c.chatId), isTrue);
    });
  }

  for (final byServer in [false, true]) {
    test('a first answer stopped before its first word'
        '${byServer ? ', elsewhere,' : ''} is not looked for once the other '
        'has ended', () async {
      final delays = TurnsService.syncRetryDelays;
      addTearDown(() => TurnsService.syncRetryDelays = delays);
      final c = await compare(begun: const [1]);
      TurnsService.syncRetryDelays = const [Duration(hours: 1)];
      if (byServer) {
        c.server
          ..finish(c.chatId, c.server.compared[0])
          ..cancel(c.chatId, c.server.compared[0], const []);
      } else {
        expect(
          await c.turns.stopAnswer(c.chatId, c.server.compared[0]),
          isTrue,
        );
      }
      c.say(1, {'done': true, 'content': 'An egret.'});
      await c.heard(ConduitEvents.turnFinished);
      await c.turns.settled(c.chatId);
    });
  }
}

Map<String, Object?> _call(String status) => {
  'type': 'function_call',
  'id': 'call-1',
  'call_id': 'call-1',
  'name': 'look_up',
  'arguments': '{}',
  'status': status,
};

const _result = <String, Object?>{
  'type': 'function_call_output',
  'id': 'result-1',
  'call_id': 'call-1',
  'status': 'completed',
  'output': [
    {'type': 'input_text', 'text': 'Grey, with a long neck'},
  ],
};

Map<String, Object?> _message(String status) => {
  'type': 'message',
  'id': 'message-1',
  'role': 'assistant',
  'status': status,
  'content': [
    {'type': 'output_text', 'text': status == 'completed' ? 'A heron.' : ''},
  ],
};

extension on FakeOwuiChats {
  /// Stores [answerId] as finished, as Open WebUI does with a stopped answer.
  void finish(String chatId, String answerId) {
    final history = (stored[chatId]!['chat'] as Map)['history'] as Map;
    ((history['messages'] as Map)[answerId] as Map)['done'] = true;
  }
}

final class _Comparison {
  _Comparison(this.server, this.turns, this.locks);

  final FakeOwuiChats server;
  final TurnsService turns;
  final ChatLocks locks;
  late String chatId;
  final events = <EventEnvelope>[];
  final _waiting = <(bool Function(EventEnvelope), Completer<void>)>[];
  var _words = 0;

  void hear(EventEnvelope event) {
    events.add(event);
    _waiting.removeWhere((wait) {
      if (!wait.$1(event)) return false;
      wait.$2.complete();
      return true;
    });
  }

  Future<void> _until(bool Function(EventEnvelope) wanted) {
    if (events.any(wanted)) return Future.value();
    final heard = Completer<void>();
    _waiting.add((wanted, heard));
    return heard.future;
  }

  Future<void> heard(String event, {int? slot}) => _until(
    (e) =>
        e.event == event &&
        (slot == null || e.payload['messageId'] == server.compared[slot]),
  );

  void say(int slot, Map<String, dynamic> data) =>
      server.say(chatId, server.compared[slot], data);

  /// The user lets the tool that answer [slot] waits with run.
  Future<void> approve(int slot) => turns.resolveStoredPrompt(
    chatId,
    OpenWebUiPendingToolPrompt(
      messageId: server.compared[slot],
      callId: 'call-1',
      toolName: 'look_up',
      prompt: const OpenWebUiComposerPrompt(
        identity: 'call-1',
        kind: OpenWebUiComposerPromptKind.toolApproval,
      ),
    ),
    OpenWebUiToolCallAction.approve,
    null,
  );

  /// Answer [slot] writes on, and the window has it: so has it what came
  /// before.
  Future<void> writes(int slot) {
    final text = 'Word ${++_words}';
    say(slot, {'content': text});
    return _until(
      (e) =>
          e.event == ConduitEvents.turnDelta &&
          e.payload['messageId'] == server.compared[slot] &&
          e.payload['text'] == text,
    );
  }

  /// The answers whose end the window was told, by slot.
  List<int> get ended => [
    for (final e in events)
      if (e.event == ConduitEvents.turnCompleted ||
          e.event == ConduitEvents.turnFailed)
        server.compared.indexOf('${e.payload['messageId']}'),
  ];
}
