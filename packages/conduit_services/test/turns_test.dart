@TestOn('vm')
library;

import 'dart:async';
import 'dart:io';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        chatMessagesProvider,
        chatSessionRegistryProvider,
        isChatStreamingProvider;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/features/chat/services/chat_draft_queue.dart'
    show chatDraftQueueAdmissionWaitProvider;
import 'package:conduit_core/features/terminal/providers/terminal_providers.dart'
    show terminalDisplayFileProvider;
import 'package:conduit_core/database/database_provider.dart'
    show directLocalDatabaseProvider;
import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_core/features/tools/providers/tools_providers.dart'
    show selectedToolIdsProvider;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        modelsProvider,
        selectedModelProvider,
        shownChatsProvider;
import 'package:conduit_core/sync/chat_locks.dart' show chatLocksProvider;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/core.dart';
import 'support/scripted_openai.dart';
import 'support/window.dart';

/// `turns.*` over the core's chat library, against a direct connection to a
/// scripted provider: several chats answering at once, each window hearing
/// only its own chat, stop, regenerate, edit, rate, a refusal, and a window
/// that arrives mid-answer.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late ScriptedOpenAi provider;
  late EventBus events;
  late TurnsService turns;
  late ChatsService chats;
  late UiRequestsService ui;
  late ChatPromptsService prompts;
  late String model;
  late String otherModel;
  final windows = <String, List<EventEnvelope>>{};
  final previousLinger = TurnsService.lingerAfterTurn;

  List<EventEnvelope> window(String id) =>
      windows.putIfAbsent(id, () => <EventEnvelope>[]);

  final hearing =
      <(String, bool Function(EventEnvelope), Completer<EventEnvelope>)>[];

  void open(String id) {
    window(id);
    events.attach(id, (envelope) {
      window(id).add(envelope);
      hearing.removeWhere((waiter) {
        final (windowId, test, heard) = waiter;
        if (windowId != id || !test(envelope)) return false;
        heard.complete(envelope);
        return true;
      });
    });
  }

  /// The first event [windowId] heard since its [from]th, or hears next,
  /// that [test] takes.
  Future<EventEnvelope> heard(
    String windowId,
    bool Function(EventEnvelope) test, {
    int from = 0,
  }) {
    final already = window(windowId).skip(from).where(test).firstOrNull;
    if (already != null) return Future<EventEnvelope>.value(already);
    final heard = Completer<EventEnvelope>();
    hearing.add((windowId, test, heard));
    return heard.future;
  }

  Iterable<EventEnvelope> of(String windowId, String event) =>
      window(windowId).where((envelope) => envelope.event == event);

  Future<void> until(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) {
        fail('timed out waiting');
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
  }

  bool ended(String windowId, String messageId) => window(windowId).any(
    (envelope) =>
        (envelope.event == ConduitEvents.turnCompleted ||
            envelope.event == ConduitEvents.turnFailed) &&
        envelope.payload['messageId'] == messageId,
  );

  setUpAll(() async {
    TurnsService.lingerAfterTurn = const Duration(milliseconds: 300);
    temporary = Directory.systemTemp.createTempSync('turns-test');
    runtime = await startTestCore(temporary);
    provider = await ScriptedOpenAi.start();
    final direct = DirectService(runtime.container);
    await direct.setPreferred(preferred: true);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Scripted',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['scripted-model', 'other-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'scripted-model');
    otherModel = DirectModelId.encode(
      saved.connections.single.id,
      'other-model',
    );
    events = EventBus();
    ui = UiRequestsService(events);
    prompts = ChatPromptsService(events);
    turns = TurnsService(
      runtime.container,
      events,
      uiRequests: ui,
      chatPrompts: prompts,
    );
    chats = ChatsService(runtime.container, events: events);
  });

  tearDownAll(() async {
    TurnsService.lingerAfterTurn = previousLinger;
    await turns.dispose();
    chats.dispose();
    await provider.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  setUp(() => windows.clear());

  test('two chats answer at once, each heard only by its own window', () async {
    open('window-a');
    open('window-b');
    final a = await turns.send(
      SendTurn(model: model, text: 'hold:a alpha beta gamma'),
    );
    final b = await turns.send(
      SendTurn(model: model, text: 'hold:b one two three'),
    );
    expect(a.chatId, isNot(b.chatId));
    expect(a.chatId, startsWith('direct-local:'));
    subscribeWindow(events, turns, 'window-a', <String>[a.chatId]);
    subscribeWindow(events, turns, 'window-b', <String>[b.chatId]);

    // Both are running at the same time, each in its own scope.
    expect(turns.activeChatIds, containsAll(<String>[a.chatId, b.chatId]));
    expect(
      runtime.container.read(chatSessionRegistryProvider).scopes.length,
      greaterThanOrEqualTo(2),
    );
    await until(
      () =>
          (turns.progress(a.chatId)?.text.contains('gamma') ?? false) &&
          (turns.progress(b.chatId)?.text.contains('three') ?? false),
    );

    provider.release('b');
    await until(() => ended('window-b', b.assistantMessageId));
    // A is still answering after B has finished.
    expect(turns.activeChatIds, contains(a.chatId));
    expect(turns.activeChatIds, isNot(contains(b.chatId)));
    provider.release('a');
    await until(() => ended('window-a', a.assistantMessageId));

    for (final (windowId, accepted, words)
        in <(String, SendTurnAccepted, String)>[
          ('window-a', a, 'alpha beta gamma'),
          ('window-b', b, 'one two three'),
        ]) {
      final heard = window(windowId).where((e) => e.scope != null).toList();
      expect(heard, isNotEmpty);
      // Every scoped event this window heard was about its own chat.
      expect(heard.map((e) => e.scope).toSet(), <String>{accepted.chatId});
      // A queue state names no answer: it says the chat is answering.
      expect(
        heard
            .where((e) => e.event != ConduitEvents.queueChanged)
            .map((e) => e.payload['messageId'])
            .toSet(),
        <String>{accepted.assistantMessageId},
      );
      final completed = TurnCompleted.fromJson(
        of(windowId, ConduitEvents.turnCompleted).single.payload,
      );
      expect(completed.text, words);
    }

    // Stored, each with its own answer.
    await until(() => turns.activeChatIds.isEmpty);
    final storedA = await chats.get(a.chatId);
    final storedB = await chats.get(b.chatId);
    expect(storedA!.messages.map((m) => m.content), <String>[
      'hold:a alpha beta gamma',
      'alpha beta gamma',
    ]);
    expect(storedB!.messages.map((m) => m.content), <String>[
      'hold:b one two three',
      'one two three',
    ]);
  });

  test(
    'a window that subscribes mid-answer is sent the answer so far',
    () async {
      open('early');
      final accepted = await turns.send(
        SendTurn(model: model, text: 'hold:mid first second third'),
      );
      subscribeWindow(events, turns, 'early', <String>[accepted.chatId]);
      await until(
        () => turns.progress(accepted.chatId)?.text.contains('third') ?? false,
      );

      open('late');
      subscribeWindow(events, turns, 'late', <String>[accepted.chatId]);
      final snapshot = TurnDelta.fromJson(
        of('late', ConduitEvents.turnDelta).single.payload,
      );
      expect(snapshot.chatId, accepted.chatId);
      expect(snapshot.messageId, accepted.assistantMessageId);
      expect(snapshot.text, 'first second third');

      provider.release('mid');
      await until(() => ended('late', accepted.assistantMessageId));
      // The window that was there from the start heard deltas, coalesced.
      expect(of('early', ConduitEvents.turnDelta), isNotEmpty);
    },
  );

  test(
    'a window that subscribes after a quick answer is sent its end',
    () async {
      open('slow-window');
      final accepted = await turns.send(SendTurn(model: model, text: 'quick'));
      await until(() => turns.progress(accepted.chatId) == null);
      subscribeWindow(events, turns, 'slow-window', <String>[accepted.chatId]);
      final completed = TurnCompleted.fromJson(
        of('slow-window', ConduitEvents.turnCompleted).single.payload,
      );
      expect(completed.text, 'Answer to: quick');
      // Not again for a window that already has the chat.
      subscribeWindow(events, turns, 'slow-window', <String>[accepted.chatId]);
      expect(of('slow-window', ConduitEvents.turnCompleted), hasLength(1));
    },
  );

  test('stop keeps what arrived and ends the turn', () async {
    open('stopper');
    final accepted = await turns.send(
      SendTurn(model: model, text: 'hold:stop partial answer'),
    );
    subscribeWindow(events, turns, 'stopper', <String>[accepted.chatId]);
    await until(
      () => turns.progress(accepted.chatId)?.text.contains('answer') ?? false,
    );

    await turns.stop(accepted.chatId);
    await until(() => ended('stopper', accepted.assistantMessageId));
    expect(turns.activeChatIds, isNot(contains(accepted.chatId)));
    final end = window('stopper').lastWhere(
      (e) =>
          e.event == ConduitEvents.turnCompleted ||
          e.event == ConduitEvents.turnFailed,
    );
    expect(end.payload['messageId'], accepted.assistantMessageId);
    final text = end.event == ConduitEvents.turnCompleted
        ? end.payload['text']
        : end.payload['partialText'];
    expect(text, contains('partial'));
    // Stopping again, with nothing running, is not an error.
    await turns.stop(accepted.chatId);
    provider.release('stop');
  });

  test(
    'Stop ends an answer left generating with nothing behind it, and the '
    'chat takes the next message',
    () async {
      open('stranded');
      final first = await turns.send(SendTurn(model: model, text: 'brief'));
      subscribeWindow(events, turns, 'stranded', <String>[first.chatId]);
      await until(() => ended('stranded', first.assistantMessageId));
      // What an earlier build could leave (a request that never went out):
      // the answer still marked as generating, with no run behind it.
      final scope = await turns.holdScope(first.chatId);
      var held = true;
      addTearDown(() {
        if (held) turns.releaseScope(first.chatId);
      });
      scope
          .read(chatMessagesProvider.notifier)
          .updateLastMessageWithFunction((m) => m.copyWith(isStreaming: true));
      expect(scope.read(isChatStreamingProvider), isTrue);
      expect(turns.activeChatIds, isNot(contains(first.chatId)));
      await expectLater(
        turns.send(
          SendTurn(model: model, chatId: first.chatId, text: 'still there?'),
        ),
        throwsA(
          isA<RpcError>().having(
            (e) => e.code,
            'code',
            ConduitErrorCodes.conflict,
          ),
        ),
      );
      final heard = of('stranded', ConduitEvents.chatsChanged).length;

      await turns.stop(first.chatId);
      expect(scope.read(isChatStreamingProvider), isFalse);
      expect(scope.read(chatMessagesProvider).last.isStreaming, isFalse);
      // The windows read the chat again: Send is back.
      expect(
        of('stranded', ConduitEvents.chatsChanged).length,
        greaterThan(heard),
      );
      held = false;
      turns.releaseScope(first.chatId);
      final next = await turns.send(
        SendTurn(model: model, chatId: first.chatId, text: 'still there?'),
      );
      await until(() => ended('stranded', next.assistantMessageId));
    },
  );

  test('a message is refused only when it has neither words nor files',
      () async {
    await expectLater(
      turns.send(SendTurn(model: model, text: '  ')),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    // Only files (a long paste attached as one, a picture): taken, as
    // Open WebUI's own composer sends it, and the file reaches the model.
    const picture =
        'data:image/png;base64,iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAA'
        'C0lEQVR42mNkYAAAAAYAAjCB0C8AAAAASUVORK5CYII=';
    final asked = provider.asked('');
    final accepted = await turns.send(
      SendTurn(model: model, text: '', fileIds: const <String>[picture]),
    );
    open('files-only');
    subscribeWindow(events, turns, 'files-only', <String>[accepted.chatId]);
    final end = await heard(
      'files-only',
      (e) =>
          (e.event == ConduitEvents.turnCompleted ||
              e.event == ConduitEvents.turnFailed) &&
          e.payload['messageId'] == accepted.assistantMessageId,
    );
    expect(end.event, ConduitEvents.turnCompleted, reason: '${end.payload}');
    final question = ((await asked)['messages'] as List).last as Map;
    expect(question['role'], 'user');
    expect(
      question['content'],
      contains(containsPair('image_url', containsPair('url', picture))),
    );
  });

  test('a second turn in a busy chat is refused', () async {
    final accepted = await turns.send(
      SendTurn(model: model, text: 'hold:busy still going'),
    );
    await expectLater(
      turns.send(
        SendTurn(model: model, chatId: accepted.chatId, text: 'and this?'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.conflict,
        ),
      ),
    );
    open('busy');
    subscribeWindow(events, turns, 'busy', <String>[accepted.chatId]);
    provider.release('busy');
    await until(() => ended('busy', accepted.assistantMessageId));
  });

  test('a follow-up is sent with the conversation so far', () async {
    open('follow');
    final first = await turns.send(SendTurn(model: model, text: 'first'));
    subscribeWindow(events, turns, 'follow', <String>[first.chatId]);
    await until(() => ended('follow', first.assistantMessageId));
    final second = await turns.send(
      SendTurn(model: model, chatId: first.chatId, text: 'second'),
    );
    expect(second.chatId, first.chatId);
    await until(() => ended('follow', second.assistantMessageId));
    final sent = provider.requests.last
        .where((m) => m['role'] != 'system')
        .map((m) => m['content'])
        .toList();
    expect(sent, <Object?>['first', 'Answer to: first', 'second']);
  });

  test('regenerate answers again as a new version', () async {
    open('regen');
    final first = await turns.send(SendTurn(model: model, text: 'regen me'));
    subscribeWindow(events, turns, 'regen', <String>[first.chatId]);
    await until(() => ended('regen', first.assistantMessageId));

    final again = await turns.regenerate(
      RegenerateTurn(chatId: first.chatId, messageId: first.assistantMessageId),
    );
    expect(again.chatId, first.chatId);
    expect(again.userMessageId, first.userMessageId);
    final completed = of('regen', ConduitEvents.turnCompleted).length;
    await until(
      () => of('regen', ConduitEvents.turnCompleted).length > completed,
    );
    expect(
      of('regen', ConduitEvents.turnStarted).last.payload['messageId'],
      again.assistantMessageId,
    );

    await until(() => turns.activeChatIds.isEmpty);
    final stored = await chats.get(first.chatId);
    final answer = stored!.messages.last;
    expect(answer.id, again.assistantMessageId);
    expect(answer.content, 'Answer to: regen me');
    // The name it had from its start, and its earlier version has.
    final name = answer.answer!.displayName;
    expect(name, isNotEmpty);
    expect(
      of('regen', ConduitEvents.turnStarted).last.payload['displayNames'],
      {answer.id: name},
    );
    expect(answer.versions.map((v) => v.displayName), everyElement(name));
    // The first answer is still reachable, as another version: a direct
    // chat keeps it on the answer's versions, as mobile does.
    expect(answer.versions, isNotEmpty);
  });

  test('regenerate and edit run on the model selected now, keeping the '
      "chat's tools", () async {
    open('selected');
    // Over once `turn.finished` says so: the chat takes another turn then.
    // A direct chat's regenerated answer keeps its id, so only what was
    // heard since [from] counts.
    Future<void> answered(String messageId, int from) => heard(
      'selected',
      (envelope) =>
          envelope.event == ConduitEvents.turnFinished &&
          envelope.payload['messageId'] == messageId,
      from: from,
    );
    int heardSoFar() => window('selected').length;
    final firstAsked = provider.asked('pick again');
    final first = await turns.send(
      SendTurn(model: model, text: 'pick again', toolIds: ['sample-tool']),
    );
    subscribeWindow(events, turns, 'selected', <String>[first.chatId]);
    expect((await firstAsked)['model'], 'scripted-model');
    await answered(first.assistantMessageId, 0);
    // Kept open, as a window keeps the chat it shows: the tools are the
    // chat's, not the turn's.
    await turns.holdScope(first.chatId);
    addTearDown(() => turns.releaseScope(first.chatId));
    final listed = await runtime.container.read(modelsProvider.future);
    final selection = runtime.container.read(selectedModelProvider.notifier);
    final previous = runtime.container.read(selectedModelProvider);
    selection.set(listed.firstWhere((m) => m.id == otherModel));
    addTearDown(() => selection.set(previous));

    final regenerateAsked = provider.asked('pick again');
    final beforeRegenerate = heardSoFar();
    final again = await turns.regenerate(
      RegenerateTurn(chatId: first.chatId, messageId: first.assistantMessageId),
    );
    final scope = turns.scopeOf(first.chatId)!;
    expect(scope.read(selectedToolIdsProvider), <String>['sample-tool']);
    expect((await regenerateAsked)['model'], 'other-model');
    await answered(again.assistantMessageId, beforeRegenerate);

    final editAsked = provider.asked('pick once more');
    final beforeEdit = heardSoFar();
    final edited = await turns.edit(
      EditTurn(
        chatId: first.chatId,
        messageId: first.userMessageId,
        text: 'pick once more',
      ),
    );
    expect(scope.read(selectedToolIdsProvider), <String>['sample-tool']);
    expect((await editAsked)['model'], 'other-model');
    await answered(edited.assistantMessageId, beforeEdit);
  });

  test('regenerate and edit after the chat closed take the tools the '
      'request names', () async {
    open('named');
    // Over once `turn.finished` says so, heard since [from].
    Future<void> answered(String messageId, int from) => heard(
      'named',
      (envelope) =>
          envelope.event == ConduitEvents.turnFinished &&
          envelope.payload['messageId'] == messageId,
      from: from,
    );
    int heardSoFar() => window('named').length;
    // Closed once its stored copy has the answer: nothing of the last
    // turn's composer is left to keep.
    Future<void> close(String chatId) async {
      await turns.settled(chatId);
      turns.forgetIdle(chatId);
      expect(turns.scopeOf(chatId), isNull);
    }

    final first = await turns.send(SendTurn(model: model, text: 'tools here'));
    subscribeWindow(events, turns, 'named', <String>[first.chatId]);
    await answered(first.assistantMessageId, 0);
    await close(first.chatId);

    final beforeRegenerate = heardSoFar();
    final again = await turns.regenerate(
      RegenerateTurn(
        chatId: first.chatId,
        messageId: first.assistantMessageId,
        model: model,
        toolIds: <String>['sample-tool'],
      ),
    );
    final scope = turns.scopeOf(first.chatId)!;
    expect(scope.read(selectedToolIdsProvider), <String>['sample-tool']);
    await answered(again.assistantMessageId, beforeRegenerate);
    await close(first.chatId);

    final beforeEdit = heardSoFar();
    final edited = await turns.edit(
      EditTurn(
        chatId: first.chatId,
        messageId: first.userMessageId,
        text: 'tools there',
        model: model,
        toolIds: <String>['other-tool'],
      ),
    );
    expect(
      turns.scopeOf(first.chatId)!.read(selectedToolIdsProvider),
      <String>['other-tool'],
    );
    await answered(edited.assistantMessageId, beforeEdit);
  });

  test('regenerate and edit refuse what they cannot act on', () async {
    open('refuse');
    final first = await turns.send(SendTurn(model: model, text: 'subject'));
    subscribeWindow(events, turns, 'refuse', <String>[first.chatId]);
    await until(() => ended('refuse', first.assistantMessageId));
    await expectLater(
      turns.regenerate(
        RegenerateTurn(chatId: first.chatId, messageId: 'no-such-message'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
    await expectLater(
      turns.edit(
        EditTurn(
          chatId: first.chatId,
          messageId: first.assistantMessageId,
          text: 'not a question',
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
  });

  test('edit asks the new question beside the old one', () async {
    open('edit');
    final first = await turns.send(
      SendTurn(model: model, text: 'old question'),
    );
    subscribeWindow(events, turns, 'edit', <String>[first.chatId]);
    await until(() => ended('edit', first.assistantMessageId));

    final edited = await turns.edit(
      EditTurn(
        chatId: first.chatId,
        messageId: first.userMessageId,
        text: 'new question',
      ),
    );
    expect(edited.chatId, first.chatId);
    expect(edited.userMessageId, isNot(first.userMessageId));
    await until(() => ended('edit', edited.assistantMessageId));
    final completed = TurnCompleted.fromJson(
      of('edit', ConduitEvents.turnCompleted).last.payload,
    );
    expect(completed.text, 'Answer to: new question');

    await until(() => turns.activeChatIds.isEmpty);
    final stored = await chats.get(first.chatId);
    expect(stored!.messages.map((m) => m.content), <String>[
      'new question',
      'Answer to: new question',
    ]);
  });

  // The window keeps an edit's words until the edit is taken.
  // With the disk full, and with only the turn's own write refused: what it
  // leaves must not store the question after all.
  for (final refusing in [
    'INSERT ON messages',
    'UPDATE OF updated_at ON chats',
  ]) {
    test('an edit the device cannot store is refused, and the chat is as it '
      'was, on the page and stored (before $refusing)', () async {
    open('full');
    final first = await turns.send(SendTurn(model: model, text: 'wren'));
    subscribeWindow(events, turns, 'full', <String>[first.chatId]);
    Future<void> answered(String messageId) => heard(
      'full',
      (envelope) =>
          envelope.event == ConduitEvents.turnCompleted &&
          envelope.payload['messageId'] == messageId,
    );
    await answered(first.assistantMessageId);
    await turns.settled(first.chatId);
    final started = of('full', ConduitEvents.turnStarted).length;
    // Held: the chat stays open, and is read as its page shows it.
    final scope = await turns.holdScope(first.chatId);
    addTearDown(() => turns.releaseScope(first.chatId));
    final database = runtime.container.read(directLocalDatabaseProvider);
    await database.customStatement(
      'CREATE TRIGGER full BEFORE $refusing '
      "BEGIN SELECT RAISE(ABORT, 'disk full'); END",
    );
    var full = true;
    Future<void> makeRoom() async {
      if (full) await database.customStatement('DROP TRIGGER full');
      full = false;
    }

    addTearDown(makeRoom);
    final edit = EditTurn(
      chatId: first.chatId,
      messageId: first.userMessageId,
      text: 'rook',
    );
    await expectLater(turns.edit(edit), throwsA(isA<RpcError>()));
    for (final shown in [
      scope.read(chatMessagesProvider),
      scope.read(activeConversationProvider)!.messages,
    ]) {
      expect(shown.map((m) => m.content), <String>['wren', 'Answer to: wren']);
    }
    expect(of('full', ConduitEvents.turnStarted), hasLength(started));
    // Behind any write the refusal left waiting for the chat.
    final stored = await runtime.container
        .read(chatLocksProvider)
        .runExclusive(first.chatId, () => chats.get(first.chatId));
    expect(
      stored!.messages.map((m) => m.content),
      <String>['wren', 'Answer to: wren'],
    );

    await makeRoom();
    final taken = await turns.edit(edit);
    await answered(taken.assistantMessageId);
    expect(
      scope.read(chatMessagesProvider).map((m) => m.content),
      <String>['rook', 'Answer to: rook'],
    );
  });
  }

  test('a chat with a Direct model is exported as its transcript alone',
      () async {
    open('export');
    final sent = await turns.send(SendTurn(model: model, text: 'wren'));
    subscribeWindow(events, turns, 'export', <String>[sent.chatId]);
    await heard(
      'export',
      (envelope) => envelope.event == ConduitEvents.turnCompleted,
    );
    await turns.settled(sent.chatId);
    final chat = (await chats.get(sent.chatId))!;
    for (final (export, markdownOnly) in [
      (chat.abilities.export, chat.abilities.exportMarkdownOnly),
      (chat.summary.menu.export, chat.summary.menu.exportMarkdownOnly),
    ]) {
      expect((export, markdownOnly), (true, true));
    }

    final file = await chats.export(
      ExportChat(chatId: sent.chatId, format: ChatExportFormat.markdown),
    );
    expect(file.fileName, endsWith('.md'));
    expect(file.content, contains('## User\n\nwren\n\n## Assistant ('));
    expect(file.content, endsWith(')\n\nAnswer to: wren\n'));
    await expectLater(
      chats.export(
        ExportChat(chatId: sent.chatId, format: ChatExportFormat.json),
      ),
      throwsA(
        isA<RpcError>().having(
          (error) => error.code,
          'code',
          ConduitErrorCodes.unsupported,
        ),
      ),
    );
  });

  test('an edit that is stored and fails before it is asked counts as taken',
      () async {
    open('unread-file');
    final first = await turns.send(SendTurn(model: model, text: 'wren'));
    subscribeWindow(events, turns, 'unread-file', <String>[first.chatId]);
    await heard(
      'unread-file',
      (envelope) => envelope.event == ConduitEvents.turnCompleted,
    );
    await turns.settled(first.chatId);
    final scope = await turns.holdScope(first.chatId);
    addTearDown(() => turns.releaseScope(first.chatId));
    // A file nobody can read any more: found out once the edit is stored.
    scope
        .read(chatMessagesProvider.notifier)
        .updateMessageById(
          first.userMessageId,
          (m) => m.copyWith(attachmentIds: ['gone']),
        );
    final taken = await turns.edit(
      EditTurn(
        chatId: first.chatId,
        messageId: first.userMessageId,
        text: 'rook',
      ),
    );
    await heard(
      'unread-file',
      (envelope) =>
          envelope.event == ConduitEvents.turnFailed &&
          envelope.payload['messageId'] == taken.assistantMessageId,
    );
    expect(
      scope.read(chatMessagesProvider).map((m) => m.content),
      <String>['rook', ''],
    );
  });

  test('Stop ends an edit whose answer shows before the chat has taken it',
      () async {
    open('stopped-edit');
    final first = await turns.send(SendTurn(model: model, text: 'wren'));
    subscribeWindow(events, turns, 'stopped-edit', <String>[first.chatId]);
    await heard(
      'stopped-edit',
      (envelope) => envelope.event == ConduitEvents.turnCompleted,
    );
    await turns.settled(first.chatId);
    final scope = await turns.holdScope(first.chatId);
    addTearDown(() => turns.releaseScope(first.chatId));
    // The device's store is busy: the edit waits to be stored.
    final database = runtime.container.read(directLocalDatabaseProvider);
    final free = Completer<void>();
    final held = Completer<void>();
    final busy = database.transaction(() async {
      held.complete();
      await free.future;
    });
    addTearDown(() => free.isCompleted ? null : free.complete());
    await held.future;
    final shown = Completer<void>();
    scope.listen(chatMessagesProvider, (_, messages) {
      if (messages.any((m) => m.content == 'rook') && !shown.isCompleted) {
        shown.complete();
      }
    });
    final edit = turns.edit(
      EditTurn(
        chatId: first.chatId,
        messageId: first.userMessageId,
        text: 'rook',
      ),
    );
    unawaited(edit.then((_) {}, onError: (Object _) {}));
    await shown.future;
    final stopping = turns.stop(first.chatId);
    await pumpEventQueue();
    free.complete();
    await busy;
    await stopping;
    final accepted = await edit;
    final end = await heard(
      'stopped-edit',
      (envelope) =>
          envelope.event == ConduitEvents.turnCompleted &&
          envelope.payload['messageId'] == accepted.assistantMessageId,
    );
    expect(TurnCompleted.fromJson(end.payload).text, isEmpty);
    expect(
      scope.read(chatMessagesProvider).map((m) => m.content),
      <String>['rook', ''],
    );
  });

  test('a refused turn fails with the provider\'s words', () async {
    open('fails');
    final accepted = await turns.send(SendTurn(model: model, text: 'fail'));
    subscribeWindow(events, turns, 'fails', <String>[accepted.chatId]);
    await until(() => ended('fails', accepted.assistantMessageId));
    final failed = TurnFailed.fromJson(
      of('fails', ConduitEvents.turnFailed).single.payload,
    );
    expect(failed.chatId, accepted.chatId);
    expect(failed.messageId, accepted.assistantMessageId);
    expect(failed.code, ConduitErrorCodes.serverError);
    // As the banner says it, never the stored text.
    expect(
      failed.args['detail'],
      allOf(startsWith('Scripted has a problem'), contains('scripted refusal')),
    );
    expect(of('fails', ConduitEvents.turnCompleted), isEmpty);
  });

  test('rating needs a stored chat on an Open WebUI account', () async {
    await expectLater(
      turns.rate(
        const RateTurn(chatId: 'local:anything', messageId: 'm', rating: 1),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    await expectLater(
      turns.rate(const RateTurn(chatId: 'chat', messageId: 'm', rating: 3)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
    // A direct-only daemon has no account to record it on.
    await expectLater(
      turns.rate(const RateTurn(chatId: 'chat', messageId: 'm', rating: 1)),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.unauthenticated,
        ),
      ),
    );
  });

  test('a score that does not fit the thumb, and a temporary chat\'s '
      'rating, are refused before any server is asked', () async {
    Matcher refused(String code) =>
        throwsA(isA<RpcError>().having((e) => e.code, 'code', code));
    await expectLater(
      turns.rate(
        const RateTurn(
          chatId: 'chat',
          messageId: 'm',
          rating: 1,
          details: RatingDetailsDto(score: 4),
        ),
      ),
      refused(ConduitErrorCodes.invalidParams),
    );
    await expectLater(
      turns.feedback(const AnswerRef(chatId: 'local:anything', messageId: 'm')),
      refused(ConduitErrorCodes.invalidParams),
    );
    await expectLater(
      turns.unrate(const AnswerRef(chatId: 'local:anything', messageId: 'm')),
      refused(ConduitErrorCodes.invalidParams),
    );
    // A direct-only daemon has no account to read or remove one on.
    await expectLater(
      turns.feedback(const AnswerRef(chatId: 'chat', messageId: 'm')),
      refused(ConduitErrorCodes.unauthenticated),
    );
    await expectLater(
      turns.unrate(const AnswerRef(chatId: 'chat', messageId: 'm')),
      refused(ConduitErrorCodes.unauthenticated),
    );
  });

  test('Stop This Response with nothing running stops nothing', () async {
    expect(await turns.stopAnswer('chat', 'm'), isFalse);
  });

  test('a prompt or file raised in a chat reaches its windows', () async {
    open('prompted');
    final accepted = await turns.send(
      SendTurn(model: model, text: 'hold:prompt thinking'),
    );
    subscribeWindow(events, turns, 'prompted', <String>[accepted.chatId]);
    final scope = runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .singleWhere((s) => s.conversation?.id == accepted.chatId);

    // A confirmation Open WebUI raised over the socket, as the core holds
    // it for the chat on screen.
    Object? acknowledged;
    scope.container
        .read(openWebUiLivePromptProvider.notifier)
        .handleSocketRequest(
          conversationId: accepted.chatId,
          type: 'confirmation',
          data: const {
            'title': 'Delete the draft?',
            'message': 'It cannot return.',
          },
          acknowledge: (response) => acknowledged = response,
        );
    // It docks in its chat (`chatPrompts.changed`), not as a `ui.request`.
    await until(
      () => of('prompted', ConduitEvents.chatPromptsChanged).isNotEmpty,
    );
    final asked = ChatPromptState.fromJson(
      of('prompted', ConduitEvents.chatPromptsChanged).last.payload,
    ).prompt!;
    expect(asked.kind, ChatPromptKind.confirmation);
    expect(asked.title, 'Delete the draft?');
    expect(asked.message, 'It cannot return.');
    expect(of('prompted', ConduitEvents.uiRequest), isEmpty);
    expect(
      (await prompts.get(ChatPromptRef(chatId: accepted.chatId))).prompt?.id,
      asked.id,
    );
    final decided = await prompts.decide(
      ChatPromptDecision(
        chatId: accepted.chatId,
        promptId: asked.id,
        approved: true,
      ),
    );
    expect(decided.accepted, isTrue);
    await until(() => acknowledged != null);
    expect(acknowledged, isTrue);
    // Answered, its card goes from every window.
    await until(
      () =>
          ChatPromptState.fromJson(
            of('prompted', ConduitEvents.chatPromptsChanged).last.payload,
          ).prompt ==
          null,
    );

    // A file the model's terminal tool asked to show, by its exact name.
    scope.container.read(terminalDisplayFileProvider.notifier).handleEvent(
      'terminal:display_file',
      const {'path': '/work/notes.md '},
      modelId: 'otter',
    );
    final shown = TerminalDisplayFile.fromJson(
      of('prompted', ConduitEvents.terminalDisplayFile).single.payload,
    );
    expect(shown.chatId, accepted.chatId);
    expect(shown.path, '/work/notes.md ');
    expect(shown.modelId, 'otter');

    provider.release('prompt');
    await until(() => ended('prompted', accepted.assistantMessageId));
  });

  test('a prompt the root container holds is not offered by a host that '
      'follows no app chat', () {
    // conduitd's root has no app chat: a prompt held there, as the phone's
    // app holds one for its open chat, is no window's to answer here.
    open('root');
    subscribeWindow(events, turns, 'root', const <String>['chat-root-only']);
    final answers = <Object?>[];
    final live = runtime.container.read(openWebUiLivePromptProvider.notifier);
    live.handleSocketRequest(
      conversationId: 'chat-root-only',
      type: 'confirmation',
      data: const {'title': 'Water the fern?', 'message': ''},
      acknowledge: answers.add,
    );
    addTearDown(live.cancel);
    expect(prompts.current('chat-root-only'), isNull);
    expect(of('root', ConduitEvents.chatPromptsChanged), isEmpty);
    expect(answers, isEmpty);
  });

  test('forms the root holds are offered in their chats, and opening a chat '
      'brings up the one that waits there', () async {
    open('forms');
    final live = runtime.container.read(openWebUiLivePromptProvider.notifier);
    final answers = <(String, Object?)>[];
    Map<String, dynamic> form(String chat) => <String, dynamic>{
      'mode': 'form',
      'message': 'Which berth?',
      'server_name': 'harbour',
      'interaction_id': 'i-$chat',
      'requestedSchema': const <String, dynamic>{
        'type': 'object',
        'properties': <String, dynamic>{
          'berth': <String, dynamic>{'type': 'string'},
        },
      },
    };
    // As they come after a relaunch: both chats are kept, neither has a scope.
    final kept = runtime.container.read(openWebUiWaitingFormsProvider.notifier);
    addTearDown(() {
      kept
        ..forget('chat-a')
        ..forget('chat-b');
      live.cancel();
      runtime.container.read(shownChatsProvider.notifier).show('w/main', null);
    });
    void arrives(String chat) {
      kept.remember(chat, DateTime.now().add(const Duration(minutes: 2)));
      live.handleSocketRequest(
        conversationId: chat,
        type: 'request:elicitation',
        data: form(chat),
        acknowledge: (answer) => answers.add((chat, answer)),
      );
    }

    arrives('chat-a');
    arrives('chat-b');
    expect(prompts.current('chat-a')?.message, 'Which berth?');
    expect(prompts.current('chat-b'), isNull);

    // A window that only looks again takes nothing from the form in front.
    final looked = await prompts.get(const ChatPromptRef(chatId: 'chat-b'));
    expect(looked.prompt, isNull);
    expect(prompts.current('chat-a')?.message, 'Which berth?');

    Future<void> changed(String chat) {
      final told = Completer<void>();
      late final void Function() stop;
      stop = events.tap((event, _, payload) {
        if (event != ConduitEvents.chatPromptsChanged) return;
        if (payload['chatId'] != chat || told.isCompleted) return;
        if (prompts.current(chat) == null) return;
        told.complete();
        stop();
      });
      return told.future;
    }

    final shown = changed('chat-b');
    runtime.container
        .read(shownChatsProvider.notifier)
        .show('w/main', 'chat-b');
    await shown;
    final b = (await prompts.get(const ChatPromptRef(chatId: 'chat-b'))).prompt!;
    expect(b.kind, ChatPromptKind.elicitation);
    expect(answers, isEmpty);
    final back = changed('chat-a');
    final accepted = prompts.elicit(
      ChatPromptElicitation(
        chatId: 'chat-b',
        promptId: b.id,
        action: ChatElicitationAction.decline,
      ),
    );
    expect(accepted.accepted, isTrue);
    expect(answers.single.$1, 'chat-b');
    expect(answers.single.$2, {'action': 'decline'});
    await back;
    expect(prompts.current('chat-a')?.message, 'Which berth?');

    // One that comes for the chat on show needn't wait for one nobody sees.
    arrives('chat-b');
    expect(prompts.current('chat-b')?.message, 'Which berth?');
    expect(prompts.current('chat-a'), isNull);
  });

  test('a finished chat lets its scope go', () async {
    open('linger');
    final accepted = await turns.send(SendTurn(model: model, text: 'brief'));
    subscribeWindow(events, turns, 'linger', <String>[accepted.chatId]);
    await until(() => ended('linger', accepted.assistantMessageId));
    await until(
      () => runtime.container.read(chatSessionRegistryProvider).scopes.isEmpty,
    );
    // And the chat opens again in a new one for its next turn.
    final next = await turns.send(
      SendTurn(model: model, chatId: accepted.chatId, text: 'again'),
    );
    await until(() => ended('linger', next.assistantMessageId));
  });

  test('a temporary chat being saved takes no second save and no turn',
      () async {
    open('saving');
    final chat = await turns.send(
      SendTurn(model: model, text: 'keep me', temporary: true),
    );
    subscribeWindow(events, turns, 'saving', <String>[chat.chatId]);
    await until(() => ended('saving', chat.assistantMessageId));
    final first = turns.saveTemporary(chat.chatId);
    final second = turns.saveTemporary(chat.chatId);
    final sending = turns.send(
      SendTurn(model: model, chatId: chat.chatId, text: 'and this'),
    );
    final conflict = throwsA(
      isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.conflict),
    );
    await expectLater(second, conflict);
    await expectLater(sending, conflict);
    // This account has no Open WebUI server to save to.
    await expectLater(first, throwsA(isA<RpcError>()));
  });

  test('a chat whose messages are being deleted takes no turn meanwhile',
      () async {
    open('deleting');
    final chat = await turns.send(SendTurn(model: model, text: 'drop this'));
    subscribeWindow(events, turns, 'deleting', <String>[chat.chatId]);
    await until(() => ended('deleting', chat.assistantMessageId));
    final deleting = turns.deleteMessages(
      DeleteMessages(
        chatId: chat.chatId,
        messageIds: <String>[chat.assistantMessageId],
      ),
    );
    final sending = turns.send(
      SendTurn(model: model, chatId: chat.chatId, text: 'and this'),
    );
    await expectLater(
      sending,
      throwsA(
        isA<RpcError>().having((e) => e.code, 'code', ConduitErrorCodes.conflict),
      ),
    );
    await deleting;
  });

  // The queue's batch is the core's own send: it can come while a delete
  // is out, and a delete the server refuses puts the transcript back as it
  // was before, without the batch. So the core's admission wait holds the
  // batch until the delete is done (the send itself needs an Open WebUI
  // outbox, which this harness has not).
  test('a queued batch waits for a delete that is out', () async {
    // Queued drafts keep a chat's scope open; this test queues none, so its
    // scope stays for the batch's settle.
    final linger = TurnsService.lingerAfterTurn;
    TurnsService.lingerAfterTurn = const Duration(seconds: 10);
    addTearDown(() => TurnsService.lingerAfterTurn = linger);
    open('deleting-queue');
    final chat = await turns.send(SendTurn(model: model, text: 'drop this'));
    subscribeWindow(events, turns, 'deleting-queue', <String>[chat.chatId]);
    await until(() => ended('deleting-queue', chat.assistantMessageId));
    final scope = runtime.container
        .read(chatSessionRegistryProvider)
        .scopes
        .lastWhere((s) => s.conversation?.id == chat.chatId);
    var deleted = false;
    final deleting = turns
        .deleteMessages(
          DeleteMessages(
            chatId: chat.chatId,
            messageIds: <String>[chat.assistantMessageId],
          ),
        )
        .whenComplete(() => deleted = true);
    // The delete is admitted, and waits for a quiet transcript (at least
    // half a second) when the batch asks to go.
    await Future<void>.delayed(const Duration(milliseconds: 10));
    var deletedFirst = false;
    final admitted = scope.container
        .read(chatDraftQueueAdmissionWaitProvider)()!
        .then((_) => deletedFirst = deleted);
    expect(await deleting, 1);
    await admitted;
    expect(deletedFirst, isTrue, reason: 'the batch went while the delete was out');
  });

  test('a merge naming one answer twice is refused', () async {
    await expectLater(
      turns.merge(
        const MergeTurn(
          chatId: 'any-chat',
          messageId: 'answer-a',
          targetId: 'answer-a',
          sourceIds: <String>['answer-a', 'answer-a'],
        ),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.invalidParams,
        ),
      ),
    );
  });

  test('a comparison is judged by its own models, not `model`', () async {
    // The models compared are what count; this direct chat cannot compare,
    // and says so as the core does, rather than refusing a `model` it never
    // runs.
    await expectLater(
      turns.send(
        SendTurn(
          model: DirectModelId.encode('missing', 'model'),
          compareModels: <String>[model, model],
          text: 'compare these',
        ),
      ),
      throwsA(
        isA<RpcError>()
            .having((e) => e.code, 'code', ConduitErrorCodes.invalidParams)
            .having((e) => e.args['reason'], 'reason', 'unavailable'),
      ),
    );
  });

  test('an unknown model is refused rather than guessed', () async {
    await expectLater(
      turns.send(
        SendTurn(model: DirectModelId.encode('missing', 'model'), text: 'hi'),
      ),
      throwsA(
        isA<RpcError>().having(
          (e) => e.code,
          'code',
          ConduitErrorCodes.notFound,
        ),
      ),
    );
  });
}
