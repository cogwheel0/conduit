import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show startNewChat;
import 'package:conduit_core/features/direct_connections/direct_connections.dart'
    show directModelDiscoveryProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/models/model.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:riverpod/riverpod.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// A native page's turn in the app's open chat goes to the model of the moment
/// it was asked for, whatever the app picks while the host gets it ready.
void main() {
  late ProviderContainer app;
  late ScriptedOpenAi provider;
  late EventBus events;
  late TurnsService turns;
  late Model heron;
  late Model egret;

  setUp(() async {
    final temporary = Directory.systemTemp.createTempSync('open-chat-model');
    addTearDown(() => temporary.deleteSync(recursive: true));
    final runtime = await startTestCore(temporary);
    addTearDown(runtime.dispose);
    app = runtime.container;
    provider = await ScriptedOpenAi.start();
    addTearDown(provider.close);
    final direct = DirectService(app);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['heron', 'egret'],
      ),
    );
    holdAppChat(runtime);
    final models = (await app.read(directModelDiscoveryProvider.future)).models;
    Model named(String name) => models.firstWhere(
      (model) =>
          model.id == DirectModelId.encode(saved.connections.single.id, name),
    );
    heron = named('heron');
    egret = named('egret');
    events = EventBus();
    turns = TurnsService(app, events, followsAppChat: true);
    addTearDown(turns.dispose);
  });

  void pick(Model model) {
    app.read(selectedModelProvider.notifier).set(model);
    app.read(isManualModelSelectionProvider.notifier).set(true);
  }

  /// Runs [turn] to the end of its answer.
  Future<SendTurnAccepted> answered(Future<SendTurnAccepted> turn) async {
    final ended = <String>{};
    final wakes = StreamController<void>.broadcast();
    events.attach('window', (envelope) {
      if (envelope.event != ConduitEvents.turnFinished) return;
      ended.add(envelope.payload['messageId'] as String);
      wakes.add(null);
    });
    final sent = await turn;
    subscribeWindow(events, turns, 'window', <String>[sent.chatId]);
    while (!ended.contains(sent.assistantMessageId)) {
      await wakes.stream.first;
    }
    await turns.settled(sent.chatId);
    return sent;
  }

  Future<SendTurnAccepted> first() {
    pick(heron);
    return answered(
      turns.send(const SendTurn(text: 'Any herons?', openChat: true)),
    );
  }

  final ways =
      <(String, Future<SendTurnAccepted> Function(SendTurnAccepted sent))>[
        (
          'a message',
          (sent) => turns.send(
            SendTurn(chatId: sent.chatId, text: 'And now?', openChat: true),
          ),
        ),
        (
          'an edit',
          (sent) => turns.edit(
            EditTurn(
              chatId: sent.chatId,
              messageId: sent.userMessageId,
              // Another text each time.
              text: 'Any herons by ${sent.assistantMessageId}?',
            ),
          ),
        ),
        (
          'Regenerate',
          (sent) => turns.regenerate(
            RegenerateTurn(
              chatId: sent.chatId,
              messageId: sent.assistantMessageId,
            ),
          ),
        ),
      ];
  for (final (way, send) in ways) {
    test('$way goes to the model it was asked of', () async {
      var last = await first();
      for (final after in [0, 1, 2, 3, 5, 8, 13, 21, 34, 55]) {
        pick(heron);
        final before = provider.requests.length;
        final asked = provider.asked('');
        final going = send(last);
        for (var step = 0; step < after; step++) {
          await null;
        }
        pick(egret);
        final sent = await answered(going);
        expect(provider.requests, hasLength(before + 1), reason: 'at $after');
        expect((await asked)['model'], 'heron', reason: 'at $after');
        expect(app.read(selectedModelProvider)?.id, egret.id);
        final shown = app.read(activeConversationProvider)!.messages;
        last = SendTurnAccepted(
          chatId: sent.chatId,
          userMessageId: shown.lastWhere((m) => m.role == 'user').id,
          assistantMessageId: shown.last.id,
        );
      }
    });
  }

  // One the app could not send with: nothing asks it.
  const signedOut = Model(id: 'harbor', name: 'Harbor');
  for (final newChat in [true, false]) {
    test('a message ${newChat ? 'in a new chat ' : ''}is not refused for what '
        'is picked after it', () async {
      final sent = newChat ? null : await first();
      for (final after in [0, 1, 2, 3, 5, 8]) {
        if (newChat) startNewChat(app, modelForNewConversation: heron);
        pick(heron);
        final asked = provider.asked('');
        final going = turns.send(
          SendTurn(chatId: sent?.chatId, text: 'And now?', openChat: true),
        );
        for (var step = 0; step < after; step++) {
          await null;
        }
        pick(signedOut);
        await answered(going);
        expect((await asked)['model'], 'heron', reason: 'at $after');
      }
    });
  }

  test('a model the request names goes before the app\'s own', () async {
    final sent = await first();
    final asked = provider.asked('');
    await answered(
      turns.send(
        SendTurn(
          chatId: sent.chatId,
          text: 'And now?',
          model: egret.id,
          openChat: true,
        ),
      ),
    );
    expect((await asked)['model'], 'egret');
  });
}
