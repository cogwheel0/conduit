@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// Who answers in a temporary chat, one message after another.
enum _By { direct, apple, openWebUi }

/// A temporary chat, asked one model and then another. Its session closes a
/// while after an answer; the chat goes on the same either way.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ScriptedOpenAi provider;
  late TurnsService turns;
  late Map<_By, String> models;

  /// What the turn that writes an answer came to, by the answer's id.
  final ended = <String, Completer<TurnFinished>>{};
  Completer<TurnFinished> endOf(String id) =>
      ended.putIfAbsent(id, Completer<TurnFinished>.new);

  /// What the Mac's own model was asked: each time every message, oldest first.
  final appleRequests = <List<String>>[];

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('temporary-chat-models');
    runtime = await startTestCore(temporary);
    final container = runtime.container;
    final events = EventBus();
    runtime.apple.bind(events);
    final apple = AppleModelsService(container, bridge: runtime.apple);
    var order = 0;
    void report(AppleReport report) =>
        apple.report(report.copyWith(order: ++order), from: 'window');
    // The window's engine, which says yes to everything.
    events.attach('window', (envelope) {
      if (envelope.event != ConduitEvents.appleCommand) return;
      final command = AppleCommand.fromJson(envelope.payload);
      scheduleMicrotask(() {
        final request = command.request;
        report(
          AppleReport(
            id: command.id,
            status: command.kind == AppleCommandKind.status
                ? const AppleEngineStatus(
                    availability: AppleAvailability.available,
                    contextSize: 4096,
                    supportsCurrentLocale: true,
                  )
                : null,
          ),
        );
        if (request == null) return;
        appleRequests.add(_wordsOf(request.toJson()));
        report(
          AppleReport(
            kind: AppleReportKind.content,
            runId: request.runId,
            content: 'Yes.',
            seq: 1,
          ),
        );
        report(
          AppleReport(kind: AppleReportKind.done, runId: request.runId, seq: 2),
        );
      });
    });
    events.tap((event, _, payload) {
      if (event != ConduitEvents.turnFinished) return;
      final end = TurnFinished.fromJson(payload);
      final done = endOf(end.messageId);
      if (!done.isCompleted) done.complete(end);
    });
    report(const AppleReport(kind: AppleReportKind.ready, supported: true));

    provider = await ScriptedOpenAi.start();
    owui = await FakeOwuiAuthServer.start(
      users: const {
        'ada@example.com': (id: 'user-ada', name: 'Ada', password: 'pw-ada'),
      },
    );
    owui.models = const <String>['harbor-model'];
    final accounts = AccountsService(container, events: events);
    await accounts.add(
      AddAccount(
        server: ServerDraft(name: 'Lab', url: owui.url),
        force: true,
      ),
    );
    final auth = AuthService(container);
    await auth.loginWithPassword(
      const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
    );
    final saved = await DirectService(container).save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model'],
      ),
    );
    turns = TurnsService(container, events);
    models = {
      _By.direct: DirectModelId.encode(
        saved.connections.single.id,
        'scripted-model',
      ),
      _By.apple: DirectModelId.encode(
        kAppleOnDeviceProfileId,
        kAppleOnDeviceRemoteModelId,
      ),
      _By.openWebUi: 'harbor-model',
    };
    addTearDown(() async {
      await turns.dispose();
      auth.dispose();
      accounts.dispose();
    });
  });
  tearDownAll(() async {
    await provider.close();
    await owui.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  for (final first in _By.values) {
    for (final next in _By.values) {
      for (final closed in [false, true]) {
        test(
          'answered by ${first.name}, then asked of ${next.name}, its '
          'session ${closed ? 'closed' : 'open'}: goes on with what was said',
          () async {
            final begun = await turns.send(
              SendTurn(model: models[first], text: 'Herons?', temporary: true),
            );
            final chatId = begun.chatId;
            check((await endOf(begun.assistantMessageId).future).ok).isTrue();
            await turns.settled(chatId);
            if (closed) turns.forgetIdle(chatId);
            check(turns.hasScope(chatId)).equals(!closed);

            final requests = [
              provider.requests.length,
              appleRequests.length,
              owui.chats.completions.length,
            ];
            final sent = await turns.send(
              SendTurn(model: models[next], text: 'Egrets?', chatId: chatId),
            );
            check((await endOf(sent.assistantMessageId).future).ok).isTrue();

            check(sent.chatId).equals(chatId);
            // Asked once, of that model alone, with everything said before.
            check([
              provider.requests.length,
              appleRequests.length,
              owui.chats.completions.length,
            ]).deepEquals([
              for (final (index, count) in requests.indexed)
                index == next.index ? count + 1 : count,
            ]);
            final asked = switch (next) {
              _By.direct => _wordsOf(provider.requests.last),
              _By.apple => appleRequests.last,
              _By.openWebUi => _wordsOf(
                owui.chats.completions.last['messages'],
              ),
            };
            check(asked)
                .deepEquals(['Herons?', _answer(first, 'Herons?'), 'Egrets?']);
            check(turns.openMessages(chatId)!.map((m) => m.content.trim()))
                .deepEquals([...asked, _answer(next, 'Egrets?')]);
          },
        );
      }
    }
  }
}

/// What [by] answers to [question] here.
String _answer(_By by, String question) => switch (by) {
  _By.direct => 'Answer to: $question',
  _By.apple => 'Yes.',
  _By.openWebUi => 'The kettle is on.',
};

/// The words of every user's and assistant's message in [request], in order.
List<String> _wordsOf(Object? request) => switch (request) {
  {'role': 'user' || 'assistant', 'content': final String words} => [words],
  final Map<Object?, Object?> map => [
    for (final value in map.values) ..._wordsOf(value),
  ],
  final Iterable<Object?> list => [for (final item in list) ..._wordsOf(item)],
  _ => const [],
};
