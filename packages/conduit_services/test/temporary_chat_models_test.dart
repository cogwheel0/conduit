@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/direct_connections/direct_connections.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/account_change_chats.dart'
    show asTheAccounts;
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationInPlaceRemapProvider,
        activeConversationProvider,
        isManualModelSelectionProvider,
        modelsProvider,
        selectedModelProvider,
        userPermissionsProvider;
import 'package:conduit_core/services/settings_service.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/call_window.dart';
import 'support/core.dart';
import 'support/fake_owui_auth_server.dart';
import 'support/scripted_openai.dart';

/// Who answers in a temporary chat, one message after another.
enum _By { direct, apple, openWebUi }

/// A temporary chat, asked one model and then another. Its session closes a
/// while after an answer, which changes nothing.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late FakeOwuiAuthServer owui;
  late ScriptedOpenAi provider;
  late TurnsService turns;
  late EventBus events;
  late Map<_By, String> models;
  late AuthService auth;
  late ChatsService chats;
  late DirectFilesService files;

  /// What the turn that writes an answer came to, by the answer's id.
  final ended = <String, Completer<TurnFinished>>{};
  Completer<TurnFinished> endOf(String id) =>
      ended.putIfAbsent(id, Completer<TurnFinished>.new);

  /// What waits for a chat's queue to come to something.
  final queueWaits = <(bool Function(QueueState), Completer<QueueState>)>[];
  Future<QueueState> queueOf(String chatId, bool Function(QueueState) holds) {
    final now = turns.queueGet(chatId);
    if (holds(now)) return Future.value(now);
    final told = Completer<QueueState>();
    queueWaits.add(((queue) => queue.chatId == chatId && holds(queue), told));
    return told.future;
  }

  /// Holds the waits before a turn, while set, but for the first
  /// [pausesFree].
  Completer<void>? holdPauses;
  var pausesFree = 0;
  var pauseHeld = Completer<void>();

  /// The last words of each request the account's server had for [chatId]: one
  /// from another chat can still be on its way.
  List<String> askedIn(String chatId) => [
    for (final request in owui.chats.completions)
      if (request['chat_id'] == chatId) _wordsOf(request['messages']).last,
  ];

  /// The chats that go on under another id.
  final remaps = <(String, String)>[];
  final remapWaits = <String, Completer<String>>{};

  /// What the Mac's own model was asked: each time every message, oldest first.
  final appleRequests = <List<String>>[];

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('temporary-chat-models');
    runtime = await startTestCore(temporary);
    final container = runtime.container;
    events = EventBus();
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
      if (event == ConduitEvents.routeRemap) {
        final remap = RouteRemap.fromJson(payload);
        remaps.add((remap.fromId, remap.toId));
        remapWaits.remove(remap.fromId)?.complete(remap.toId);
      }
      if (event == ConduitEvents.queueChanged) {
        final queue = QueueState.fromJson(payload);
        for (final (holds, told) in queueWaits) {
          if (!told.isCompleted && holds(queue)) told.complete(queue);
        }
      }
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
    auth = AuthService(container);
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
    // The waits before a turn pass at once, on a clock of the test's own.
    var now = DateTime(2026, 11, 20, 9);
    files = DirectFilesService(
      container,
      resolveModel: (id) => turns.modelForTurn(id),
      readChat: (id) => turns.readChat(id),
      root: Directory('${temporary.path}/held')..createSync(),
    );
    turns = TurnsService(
      container,
      events,
      directFiles: files,
      followsAppChat: true,
      now: () => now,
      pause: (duration) {
        now = now.add(duration);
        final held = pausesFree-- > 0 ? null : holdPauses?.future;
        if (held != null && !pauseHeld.isCompleted) pauseHeld.complete();
        return held ?? Future<void>(() {});
      },
    );
    chats = ChatsService(container, events: events, temporary: turns.temporary)
      ..directFiles = files;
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
      await files.dispose();
      chats.dispose();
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

  /// Asks [by] in [chatId], and says yes where that is asked first.
  Future<SendTurnAccepted> ask(_By by, String text, String chatId) async {
    SendTurn turn(String? agreement) => SendTurn(
      model: models[by],
      text: text,
      chatId: chatId,
      earlierMessages: agreement,
    );
    try {
      return await turns.send(turn(null));
    } on RpcError catch (error) {
      check(error.args['reason']).equals('earlierMessagesNotSent');
      return turns.send(turn(error.args['agreement']));
    }
  }

  Future<String> begunWith(
    _By by, {
    void Function(String chatId)? onSent,
  }) async {
    final begun = await turns.send(
      SendTurn(model: models[by], text: 'Herons?', temporary: true),
    );
    onSent?.call(begun.chatId);
    check((await endOf(begun.assistantMessageId).future).ok).isTrue();
    await turns.settled(begun.chatId);
    return begun.chatId;
  }

  List<int> asked() => [
    provider.requests.length,
    appleRequests.length,
    owui.chats.completions.length,
  ];

  for (final order in [
    for (final first in _By.values)
      for (final next in _By.values) [first, next],
    for (final between in [_By.direct, _By.apple]) ...[
      [_By.openWebUi, between, _By.openWebUi],
      [between, _By.openWebUi, between, _By.openWebUi],
    ],
  ]) {
    for (final closed in [false, true]) {
      test('${order.map((by) => by.name).join(', then ')}, its session '
          '${closed ? 'closed' : 'open'}: each is told all that was said, one '
          'elsewhere only after a yes to what it had not been told', () async {
        var chatId = await begunWith(order.first);
        final said = ['Herons?', _answer(order.first, 'Herons?')];
        for (final (index, by) in order.indexed.skip(1)) {
          if (closed) turns.forgetIdle(chatId);
          check(turns.hasScope(chatId)).equals(!closed);
          final before = asked();
          // The Mac's own model runs here: what it is told goes nowhere.
          final unsaid = by != _By.apple && order[index - 1] != by;
          final handedOver = unsaid && by == _By.openWebUi;
          if (unsaid) {
            await check(
              turns.send(
                SendTurn(model: models[by], text: 'Egrets?', chatId: chatId),
              ),
            ).throws<RpcError>(
              (it) => it.has((e) => e.args, 'args')
                ..['reason'].equals('earlierMessagesNotSent')
                ..['server'].equals(by == _By.direct ? 'Scripted' : 'Lab')
                ..['model'].equals(
                  by == _By.direct ? 'scripted-model' : 'harbor-model',
                )
                ..not((it) => it.containsKey('serverHost'))
                ..not((it) => it.containsKey('documents')),
            );
            check(asked()).deepEquals(before);
            // Nothing of the refused message is in the chat.
            check((await turns.readChat(chatId)).messages.map(_words))
                .deepEquals(said);
            if (closed) turns.forgetIdle(chatId);
          }
          final sent = await ask(by, 'Egrets?', chatId);
          check((await endOf(sent.assistantMessageId).future).ok).isTrue();
          await turns.settled(sent.chatId);
          // Another chat, the account's, after a yes to that; the same one
          // otherwise.
          check(sent.chatId == chatId).equals(!handedOver);
          if (handedOver) {
            check(remaps).last.equals((chatId, sent.chatId));
            check(turns.hasScope(chatId)).isFalse();
            check(turns.temporary.contains(chatId)).isFalse();
            await check(turns.readChat(chatId)).throws<RpcError>();
          }
          chatId = sent.chatId;
          said.add('Egrets?');
          check(asked()).deepEquals([
            for (final (at, count) in before.indexed)
              at == by.index ? count + 1 : count,
          ]);
          check(switch (by) {
            _By.direct => _wordsOf(provider.requests.last),
            _By.apple => appleRequests.last,
            _By.openWebUi => _wordsOf(owui.chats.completions.last['messages']),
          }).deepEquals(said);
          said.add(_answer(by, 'Egrets?'));
          check(turns.openMessages(chatId)!.map(_words)).deepEquals(said);
        }
      });
    }
  }

  test('read by the id it had, a temporary chat is the one that took its '
      'place, and one that is gone is nothing: no server is asked', () async {
    final asked = <String>[];
    owui.onRequest = asked.add;
    addTearDown(() => owui.onRequest = null);
    List<String> askedByLocalId() => [
      for (final request in asked)
        if (Uri.decodeComponent(request).contains('chats/local:')) request,
    ];
    final first = await begunWith(_By.direct);
    final sent = await ask(_By.openWebUi, 'Egrets?', first);
    check((await endOf(sent.assistantMessageId).future).ok).isTrue();
    await turns.settled(sent.chatId);
    final read = await chats.get(first);
    check(read?.summary.id).equals(sent.chatId);
    check(read!.temporary).isTrue();

    await chats.delete(sent.chatId);
    check(await chats.get(first)).isNull();
    check(await chats.get(sent.chatId)).isNull();
    check(askedByLocalId()).isEmpty();

    final kept = await begunWith(_By.direct);
    final saved = (await turns.saveTemporary(kept)).chatId;
    check((await chats.get(kept))?.summary.id).equals(saved);
    check(askedByLocalId()).isEmpty();
  });

  test('a yes counts for the chat as it was asked about', () async {
    final chatId = await begunWith(_By.direct);
    SendTurn turn(String text, [String? agreement]) => SendTurn(
      model: models[_By.openWebUi],
      text: text,
      chatId: chatId,
      earlierMessages: agreement,
    );
    Future<String> agreement() => turns
        .send(turn('Egrets?'))
        .then(
          (_) => '',
          onError: (Object e) => (e as RpcError).args['agreement']!,
        );
    final early = await agreement();
    final more = await turns.send(
      SendTurn(model: models[_By.direct], text: 'And owls?', chatId: chatId),
    );
    await endOf(more.assistantMessageId).future;
    await turns.settled(chatId);
    final before = asked();
    await check(turns.send(turn('Egrets?', early))).throws<RpcError>(
      (it) => it.has((e) => e.args, 'args')
        ..['reason'].equals('earlierMessagesNotSent')
        ..['agreement'].not((it) => it.equals(early)),
    );
    check(asked()).deepEquals(before);
    check(await agreement()).not((it) => it.equals(early));
  });

  test('a message that waited is refused with what to ask, and goes out after '
      'a yes to its Send', () async {
    final chatId = await begunWith(_By.direct);
    final running = await turns.send(
      SendTurn(
        model: models[_By.direct],
        text: 'hold:owls Two',
        chatId: chatId,
      ),
    );
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'Egrets?'));
    final scope = turns.scopeOf(chatId)!;
    final account = (await scope.read(modelsProvider.future))
        .firstWhere((model) => model.id == models[_By.openWebUi]);
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    scope.read(selectedModelProvider.notifier).set(account);
    final before = owui.chats.completions.length;
    provider.release('owls');
    await endOf(running.assistantMessageId).future;
    // The batch goes once the chat has settled after the answer.
    final waiting = await queueOf(chatId, (queue) => queue.admissionFailed);
    check(waiting.drafts.single.text).equals('Egrets?');
    check(waiting.refusalArgs)
        .isNotNull()['reason']
        .equals('earlierMessagesNotSent');
    late final String agreement;
    await check(turns.queueRetry(QueueRetry(id: chatId))).throws<RpcError>(
      (it) => it
          .has((e) => agreement = e.args['agreement']!, 'agreement')
          .equals(waiting.refusalArgs!['agreement']!),
    );
    check(owui.chats.completions).length.equals(before);

    // The message takes the chat along as it goes out.
    final moved = Completer<String>();
    remapWaits[chatId] = moved;
    await turns.queueRetry(QueueRetry(id: chatId, earlierMessages: agreement));
    final gone = (chatId: await moved.future);
    await queueOf(gone.chatId, (queue) => queue.drafts.isEmpty);
    // The queue lets it go as its turn begins, before the server is asked.
    await endOf(turns.openMessages(gone.chatId)!.last.id).future;
    await turns.settled(gone.chatId);
    check(askedIn(gone.chatId)).deepEquals(['Egrets?']);
  });

  test('a yes to the Send Now of one of two messages sends that one, and the '
      'other after its answer', () async {
    // It has timed out in CI: says where it stood.
    var step = 'the first answer';
    var chat = '';
    addTearDown(() {
      final queue = turns.queueGet(chat);
      final last = turns.openMessages(chat)?.lastOrNull;
      printOnFailure(
        'waited for $step; queue ${queue.phase.name}, '
        '${queue.drafts.length} waiting, failed ${queue.admissionFailed} '
        '${queue.refusalArgs}, held ${queue.held}; last answer ${last?.id} '
        'streaming ${last?.isStreaming}, error ${last?.error?.content}, '
        'ended ${ended[last?.id]?.isCompleted}',
      );
    });
    final chatId = await begunWith(_By.direct, onSent: (id) => chat = id);
    step = 'the held turn to be taken';
    await turns.send(
      SendTurn(
        model: models[_By.direct],
        text: 'hold:coots Two',
        chatId: chatId,
      ),
    );
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'Egrets?'));
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'Rails?'));
    step = 'the list of models';
    final scope = turns.scopeOf(chatId)!;
    final account = (await scope.read(modelsProvider.future))
        .firstWhere((model) => model.id == models[_By.openWebUi]);
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    scope.read(selectedModelProvider.notifier).set(account);
    final chosen = turns.queueGet(chatId).drafts.last.id;
    step = 'the refusal of Send Now';
    final refused = await turns.queueSendNow(
      QueueDraftRef(chatId: chatId, draftId: chosen),
    );
    check(refused.outcome).equals('admissionFailed');
    check(refused.queue.drafts.map((draft) => draft.text))
        .deepEquals(['Egrets?', 'Rails?']);

    final moved = Completer<String>();
    remapWaits[chatId] = moved;
    step = 'the yes to be taken';
    await turns.queueRetry(
      QueueRetry(
        id: chatId,
        earlierMessages: refused.queue.refusalArgs!['agreement'],
        draftId: chosen,
      ),
    );
    step = 'the chat to move';
    final next = chat = await moved.future;
    step = 'the queue to empty';
    await queueOf(next, (queue) => queue.drafts.isEmpty);
    step = 'the second answer';
    await endOf(turns.openMessages(next)!.last.id).future;
    step = 'the chat to settle';
    await turns.settled(next);
    check(askedIn(next)).deepEquals(['Rails?', 'Egrets?']);
  });

  /// The files held on this computer.
  Iterable<File> held() =>
      Directory('${temporary.path}/held')
          .listSync(recursive: true)
          .whereType<File>()
          .where((file) => !file.path.endsWith('.owner'));

  /// A yes to what [chatId]'s next turn on the account's model asks.
  Future<String> yesFor(String chatId, [_By by = _By.openWebUi]) => turns
      .send(SendTurn(model: models[by], text: 'Egrets?', chatId: chatId))
      .then(
        (_) => '',
        onError: (Object e) => (e as RpcError).args['agreement']!,
      );

  /// Runs [act] during the waits of a handover: as the server is asked for the
  /// settings of the turn.
  void duringTheWaits(void Function() act) {
    owui.onRequest = (request) {
      if (request != 'GET /api/v1/users/user/settings') return;
      owui.onRequest = null;
      act();
    };
    addTearDown(() => owui.onRequest = null);
  }

  test('one deleted while it is handed over is gone, and nothing is '
      'sent', () async {
    final chatId = await begunWith(_By.direct);
    final yes = await yesFor(chatId);
    final before = (asked(), remaps.length, turns.temporary.ids.length);
    duringTheWaits(() => turns.temporary.delete(chatId));
    await check(
      turns.send(
        SendTurn(
          model: models[_By.openWebUi],
          text: 'Egrets?',
          chatId: chatId,
          earlierMessages: yes,
        ),
      ),
    ).throws<RpcError>(
      (it) => it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
    );
    check(asked()).deepEquals(before.$1);
    check(remaps).length.equals(before.$2);
    check(turns.temporary.ids).length.equals(before.$3 - 1);
  });

  group('an answer asked for again', () {
    Future<String> lastOf(String chatId) async =>
        (await turns.readChat(chatId)).messages.last.id;

    Future<SendTurnAccepted> again(
      String chatId, {
      _By by = _By.direct,
      String? agreement,
    }) async {
      final id = await lastOf(chatId);
      // A Direct answer keeps its id.
      ended.remove(id);
      return turns.regenerate(
        RegenerateTurn(
          chatId: chatId,
          messageId: id,
          model: models[by],
          earlierMessages: agreement,
        ),
      );
    }

    Future<SendTurnAccepted> againAfterYes(String chatId, _By by) async {
      try {
        return await again(chatId, by: by);
      } on RpcError catch (error) {
        check(error.args['reason']).equals('earlierMessagesNotSent');
        return again(chatId, by: by, agreement: error.args['agreement']);
      }
    }

    /// The chat as a window has it: its words, and its last answer's earlier
    /// ones.
    Future<(List<String>, List<String>)> shown(String chatId) async {
      final chat = (await chats.get(chatId))!;
      check(chat.temporary).isTrue();
      return (
        [
          for (final message in chat.messages)
            if (!message.hidden) message.content.trim(),
        ],
        [
          for (final version in chat.messages.last.versions)
            version.content.trim(),
        ],
      );
    }

    for (final closed in [false, true]) {
      test('takes the place of the first, which stays a version of it, and '
          'the chat goes on from it (its session '
          '${closed ? 'closed' : 'open'})', () async {
        provider.replies['Herons?'] = ['Grey.', 'White.'];
        final chatId = await begunWith(_By.direct);
        if (closed) turns.forgetIdle(chatId);
        final sent = await again(chatId);
        check(sent.chatId).equals(chatId);
        check((await endOf(sent.assistantMessageId).future).ok).isTrue();
        await turns.settled(chatId);
        if (closed) turns.forgetIdle(chatId);
        final (words, earlier) = await shown(chatId);
        check(words).deepEquals(['Herons?', 'White.']);
        check(earlier).deepEquals(['Grey.']);

        final next = await ask(_By.direct, 'Egrets?', chatId);
        check((await endOf(next.assistantMessageId).future).ok).isTrue();
        await turns.settled(chatId);
        check(_wordsOf(provider.requests.last))
            .deepEquals(['Herons?', 'White.', 'Egrets?']);
      });
    }

    for (final order in [
      for (final first in [_By.direct, _By.openWebUi])
        for (final next in [_By.direct, _By.openWebUi])
          for (final last in [_By.direct, _By.openWebUi]) [first, next, last],
    ]) {
      test('${order.map((by) => by.name).join(', then ')}: every earlier answer '
          'stays a version', () async {
        provider.replies['Herons?'] = ['Grey.', 'White.', 'Blue.'];
        addTearDown(() => provider.replies.remove('Herons?'));
        var chatId = await begunWith(order.first);
        final said = [(await shown(chatId)).$1.last];
        for (final by in order.skip(1)) {
          final sent = await againAfterYes(chatId, by);
          check((await endOf(sent.assistantMessageId).future).ok).isTrue();
          chatId = sent.chatId;
          await turns.settled(chatId);
          final (words, earlier) = await shown(chatId);
          check(words).length.equals(2);
          check(earlier).deepEquals(said);
          // What a window counts and steps through, where it is given.
          final last = (await chats.get(chatId))!.messages.last;
          final ids = last.siblingIds;
          check(ids.isEmpty || ids.length == said.length + 1).isTrue();
          check(last.answer!.canRegenerate).isTrue();
          said.add(words.last);
        }
      });
    }

    for (final temporary in [true, false]) {
      test('has the first as a version also where it says the same, in a '
          '${temporary ? 'temporary' : 'stored'} chat', () async {
        provider.replies['Herons?'] = ['Grey.', 'Grey.', 'Grey.'];
        addTearDown(() => provider.replies.remove('Herons?'));
        final begun = await turns.send(
          SendTurn(
            model: models[_By.direct],
            text: 'Herons?',
            temporary: temporary,
          ),
        );
        check((await endOf(begun.assistantMessageId).future).ok).isTrue();
        await turns.settled(begun.chatId);
        for (final versions in [1, 2]) {
          // A Direct answer keeps its id.
          ended.remove(begun.assistantMessageId);
          final sent = await turns.regenerate(
            RegenerateTurn(
              chatId: begun.chatId,
              messageId: begun.assistantMessageId,
              model: models[_By.direct],
            ),
          );
          // As the window expects of the stored copy.
          check(sent.assistantMessageId).equals(begun.assistantMessageId);
          check((await endOf(sent.assistantMessageId).future).ok).isTrue();
          await turns.settled(begun.chatId);
          final last = (await chats.get(begun.chatId))!.messages.last;
          check(last.content.trim()).equals('Grey.');
          check(last.versions).length.equals(versions);
        }
      });
    }

    test('comes after one that failed', () async {
      provider.refusals = 1;
      addTearDown(() => provider.refusals = 0);
      final begun = await turns.send(
        SendTurn(
          model: models[_By.direct],
          text: 'Herons?',
          temporary: true,
        ),
      );
      final chatId = begun.chatId;
      check((await endOf(begun.assistantMessageId).future).ok).isFalse();
      await turns.settled(chatId);

      final sent = await again(chatId);
      check((await endOf(sent.assistantMessageId).future).ok).isTrue();
      await turns.settled(chatId);
      final read = await turns.readChat(chatId);
      check(read.messages.map(_words))
          .deepEquals(['Herons?', _answer(_By.direct, 'Herons?')]);
      check(read.messages.last.error).isNull();
      check(_wordsOf(provider.requests.last)).deepEquals(['Herons?']);
    });

    test('and stopped leaves the chat to go on', () async {
      final begun = await turns.send(
        SendTurn(
          model: models[_By.direct],
          text: 'hold:loons Loons call',
          temporary: true,
        ),
      );
      final chatId = begun.chatId;
      await turns.stop(chatId);
      await endOf(begun.assistantMessageId).future;
      await turns.settled(chatId);
      final sent = await again(chatId);
      await turns.stop(chatId);
      await endOf(sent.assistantMessageId).future;
      await turns.settled(chatId);
      final read = await turns.readChat(chatId);
      check(read.messages).length.equals(2);
      check(read.messages.last.isStreaming).isFalse();
      provider.release('loons');
      final next = await ask(_By.direct, 'Egrets?', chatId);
      check((await endOf(next.assistantMessageId).future).ok).isTrue();
      await turns.settled(chatId);
      check((await turns.readChat(chatId)).messages).length.equals(4);
    });

    test('elsewhere goes there only after a yes, and the chat goes on as the '
        'account\'s with the first as a version', () async {
      final chatId = await begunWith(_By.direct);
      final before = asked();
      final was = await turns.readChat(chatId);
      late final String agreement;
      await check(again(chatId, by: _By.openWebUi)).throws<RpcError>(
        (it) => it.has((e) => e.args, 'args')
          ..['reason'].equals('earlierMessagesNotSent')
          ..['server'].equals('Lab')
          ..has((args) => agreement = args['agreement']!, 'agreement')
              .isNotEmpty(),
      );
      check(asked()).deepEquals(before);
      check((await turns.readChat(chatId)).messages).deepEquals(was.messages);

      final sent = await again(
        chatId,
        by: _By.openWebUi,
        agreement: agreement,
      );
      check((await endOf(sent.assistantMessageId).future).ok).isTrue();
      await turns.settled(sent.chatId);
      check(remaps).last.equals((chatId, sent.chatId));
      check(_wordsOf(owui.chats.completions.last['messages']))
          .deepEquals(['Herons?']);
      final (words, earlier) = await shown(sent.chatId);
      check(words).deepEquals(['Herons?', _answer(_By.openWebUi, 'Herons?')]);
      check(earlier).deepEquals([_answer(_By.direct, 'Herons?')]);
      check(turns.temporary.contains(sent.chatId)).isTrue();
    });

    test('by nobody named goes to the model chosen for the chat, which is the '
        'one the question names', () async {
      final chatId = await begunWith(_By.direct);
      final id = await lastOf(chatId);
      Future<SendTurnAccepted> plain(String? agreement) => turns.regenerate(
        RegenerateTurn(
          chatId: chatId,
          messageId: id,
          earlierMessages: agreement,
        ),
        selectedNow: () async => models[_By.openWebUi],
      );
      late final String agreement;
      await check(plain(null)).throws<RpcError>(
        (it) => it.has((e) => e.args, 'args')
          ..['model'].equals('harbor-model')
          ..has((args) => agreement = args['agreement']!, 'agreement')
              .isNotEmpty(),
      );
      final sent = await plain(agreement);
      check((await endOf(sent.assistantMessageId).future).ok).isTrue();
      await turns.settled(sent.chatId);
      check(owui.chats.completions.last['model']).equals('harbor-model');
    });

    test('goes nowhere once the chat was deleted meanwhile', () async {
      final chatId = await begunWith(_By.direct);
      final yes = await yesFor(chatId);
      final before = asked();
      duringTheWaits(() => turns.temporary.delete(chatId));
      await check(
        again(chatId, by: _By.openWebUi, agreement: yes),
      ).throws<RpcError>(
        (it) =>
            it.has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound),
      );
      check(asked()).deepEquals(before);
      check(turns.temporary.contains(chatId)).isFalse();
    });

    test('is all it takes: no edit, and nothing written on', () async {
      final chatId = await begunWith(_By.direct);
      final messages = (await turns.readChat(chatId)).messages;
      for (final refused in <Future<Object?> Function()>[
        () => turns.edit(
          EditTurn(
            chatId: chatId,
            messageId: messages.first.id,
            text: 'Egrets?',
            model: models[_By.direct],
          ),
        ),
        () => turns.continueAnswer(
          ContinueTurn(chatId: chatId, messageId: messages.last.id),
        ),
      ]) {
        await check(refused()).throws<RpcError>(
          (it) => it
              .has((e) => e.code, 'code')
              .equals(ConduitErrorCodes.unsupported),
        );
      }
    });
  });

  test('a delete by its old id that comes after the handover reaches the '
      'chat it went on as', () async {
    final chatId = await begunWith(_By.direct);
    final gone = await ask(_By.openWebUi, 'Egrets?', chatId);
    await endOf(gone.assistantMessageId).future;
    await turns.settled(gone.chatId);
    await chats.delete(chatId);
    check(turns.temporary.contains(gone.chatId)).isFalse();
    check(turns.temporary.isDeleted(gone.chatId)).isTrue();
  });

  test('a send refused for its files leaves the chat as it was, and they go '
      'with the chat', () async {
    final chatId = await begunWith(_By.direct);
    final yes = await yesFor(chatId);
    final file = await files.hold(
      name: 'herons.txt',
      bytes: utf8.encode('Herons at dawn.'),
      model: await turns.modelForTurn(models[_By.direct]!),
      chatId: chatId,
      chat: await turns.readChat(chatId),
    );
    final moved = remaps.length;
    await check(
      turns.send(
        SendTurn(
          model: models[_By.openWebUi],
          text: 'Egrets?',
          chatId: chatId,
          fileIds: [file.id],
          earlierMessages: yes,
        ),
      ),
    ).throws<RpcError>(
      (it) => it.has((e) => e.args['reason'], 'reason').equals('notDevice'),
    );
    // Nor is a comparison taken in a temporary chat.
    await check(
      turns.send(
        SendTurn(
          model: models[_By.openWebUi],
          text: 'Egrets?',
          chatId: chatId,
          compareModels: [models[_By.openWebUi]!, models[_By.openWebUi]!],
          earlierMessages: yes,
        ),
      ),
    ).throws<RpcError>();
    check(remaps).length.equals(moved);
    check(await yesFor(chatId)).equals(yes);

    final gone = await ask(_By.openWebUi, 'Egrets?', chatId);
    await endOf(gone.assistantMessageId).future;
    await turns.settled(gone.chatId);
    check(held()).length.equals(1);
    await chats.delete(gone.chatId);
    check(held()).isEmpty();
  });

  test(
    'Try Again moves nothing once the message that waited was removed',
    () async {
      final chatId = await begunWith(_By.direct);
      final running = await turns.send(
        SendTurn(
          model: models[_By.direct],
          text: 'hold:terns Two',
          chatId: chatId,
        ),
      );
      turns.queueAdd(QueueAdd(chatId: chatId, text: 'Egrets?'));
      final scope = turns.scopeOf(chatId)!;
      final account = (await scope.read(modelsProvider.future))
          .firstWhere((model) => model.id == models[_By.openWebUi]);
      scope.read(isManualModelSelectionProvider.notifier).set(true);
      scope.read(selectedModelProvider.notifier).set(account);
      provider.release('terns');
      await endOf(running.assistantMessageId).future;
      final waiting = await queueOf(chatId, (queue) => queue.admissionFailed);
      final moved = remaps.length;
      void remove() => turns.queueRemove(
        QueueDraftRef(chatId: chatId, draftId: waiting.drafts.single.id),
      );
      remove();
      final queue = await turns.queueRetry(
        QueueRetry(
          id: chatId,
          earlierMessages: waiting.refusalArgs!['agreement'],
        ),
      );
      check(queue.chatId).equals(chatId);
      check(queue.drafts).isEmpty();
      check(remaps).length.equals(moved);
      await turns.settled(chatId);
    },
  );

  test('Undo puts a removed message back in the chat its own went on '
      'as', () async {
    final chatId = await begunWith(_By.direct);
    final running = await turns.send(
      SendTurn(
        model: models[_By.direct],
        text: 'hold:gulls Two',
        chatId: chatId,
      ),
    );
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'Egrets?'));
    final second = turns
        .queueAdd(QueueAdd(chatId: chatId, text: 'And gulls?'))
        .drafts
        .last;
    final scope = turns.scopeOf(chatId)!;
    final account = (await scope.read(modelsProvider.future))
        .firstWhere((model) => model.id == models[_By.openWebUi]);
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    scope.read(selectedModelProvider.notifier).set(account);
    provider.release('gulls');
    await endOf(running.assistantMessageId).future;
    final waiting = await queueOf(chatId, (queue) => queue.admissionFailed);
    turns.queueRemove(QueueDraftRef(chatId: chatId, draftId: second.id));
    // What is left is tried again by itself, and refused again.
    await queueOf(chatId, (queue) => queue.admissionFailed);
    final moved = Completer<String>();
    remapWaits[chatId] = moved;
    await turns.queueRetry(
      QueueRetry(
        id: chatId,
        earlierMessages: waiting.refusalArgs!['agreement'],
      ),
    );
    final next = await moved.future;
    final back = turns.queueRestore(
      QueueDraftRef(chatId: next, draftId: second.id),
    );
    check(back.drafts.map((draft) => draft.text)).contains('And gulls?');
    await queueOf(next, (queue) => queue.drafts.isEmpty);
    await turns.settled(next);
  });

  test('a delete by the old id reaches the chat the app went on with itself, '
      'and what is held for it', () async {
    final container = runtime.container;
    final chat = await turns.readChat(await begunWith(_By.direct));
    final open = container.read(activeConversationProvider.notifier);
    addTearDown(open.clear);
    open.set(chat.copyWith(id: 'local:page'));
    final before = held().length;
    await files.hold(
      name: 'terns.txt',
      bytes: utf8.encode('Terns at noon.'),
      model: await turns.modelForTurn(models[_By.direct]!),
      chatId: 'local:page',
      chat: container.read(activeConversationProvider),
    );
    check(held()).length.equals(before + 1);
    // As the app's own page does it: no scope here has the chat.
    container
        .read(activeConversationInPlaceRemapProvider.notifier)
        .mark(fromId: 'local:page', toId: 'local:next');
    open.set(asTheAccounts(chat.copyWith(id: 'local:next')));
    await pumpEventQueue();

    final asked = owui.requests.length;
    await chats.delete('local:page');
    check(owui.requests.skip(asked).where((r) => r.startsWith('DELETE')))
        .isEmpty();
    check(container.read(activeConversationProvider)).isNull();
    check(held()).length.equals(before);
  });

  group('a delete goes to no server', () {
    Future<Iterable<String>> deletesAt(Future<void> Function() delete) async {
      final before = owui.requests.length;
      await delete();
      return owui.requests.skip(before).where((r) => r.startsWith('DELETE'));
    }

    for (final (how, delete) in <(String, Future<void> Function(String))>[
      ('one', (id) => chats.delete(id)),
      (
        'many',
        (id) =>
            chats.bulk(BulkChats(chatIds: [id], action: BulkChatAction.delete)),
      ),
    ]) {
      test('for a chat its account took along, by either id ($how)', () async {
        final chatId = await begunWith(_By.direct);
        final gone = await ask(_By.openWebUi, 'Egrets?', chatId);
        await endOf(gone.assistantMessageId).future;
        await turns.settled(gone.chatId);
        turns.forgetIdle(gone.chatId);
        await auth.loginWithPassword(
          const PasswordLogin(username: 'ada@example.com', password: 'pw-ada'),
        );
        await pumpEventQueue();
        check(turns.temporary.contains(gone.chatId)).isFalse();
        for (final id in [chatId, gone.chatId]) {
          check(await deletesAt(() => delete(id))).isEmpty();
        }
      });

      test('for one still here ($how)', () async {
        final chatId = await begunWith(_By.direct);
        check(await deletesAt(() => delete(chatId))).isEmpty();
        check(turns.temporary.isDeleted(chatId)).isTrue();
      });
    }

    test('for the app\'s own temporary chat, left for another', () async {
      final open = runtime.container.read(activeConversationProvider.notifier);
      Conversation page(String id) => Conversation(
        id: id,
        title: 'Terns',
        createdAt: DateTime.utc(2026),
        updatedAt: DateTime.utc(2026),
        messages: const [],
        metadata: const {'backend': 'direct'},
      );
      addTearDown(open.clear);
      open.set(page('local:left'));
      await pumpEventQueue();
      open.set(page('local:opened'));
      await pumpEventQueue();
      check(await deletesAt(() => chats.delete('local:left'))).isEmpty();
      check(runtime.container.read(activeConversationProvider)?.id)
          .equals('local:opened');
    });

    test('and closes the app\'s page where it shows the chat', () async {
      final chatId = await begunWith(_By.direct);
      final open = runtime.container.read(activeConversationProvider.notifier);
      addTearDown(open.clear);
      open.set(turns.temporary.conversation(chatId)!);
      await pumpEventQueue();
      check(turns.temporary.contains(chatId)).isTrue();
      final done = deletesAt(
        () => chats.bulk(
          BulkChats(chatIds: [chatId], action: BulkChatAction.delete),
        ),
      );
      check(await done).isEmpty();
      check(runtime.container.read(activeConversationProvider)).isNull();
    });

    test('but to its own for a saved chat, by the id it had before', () async {
      final chatId = await begunWith(_By.direct);
      final saved = (await turns.saveTemporary(chatId)).chatId;
      check(
        await deletesAt(() async {
          await chats.delete(chatId);
          await owui.chats.storedAs(
            () => !owui.chats.stored.containsKey(saved),
          );
        }),
      ).deepEquals(['DELETE /api/v1/chats/$saved']);
    });
  });

  test('a call in it asks too, and holding the chat for it moves '
      'nothing', () async {
    final chatId = await begunWith(_By.direct);
    Future<CallScopeHold> call([String? agreement]) => turns.holdForCall(
      chatId: chatId,
      model: models[_By.openWebUi],
      earlierMessages: agreement,
    );
    late final String agreement;
    await check(call()).throws<RpcError>(
      (it) => it
          .has((e) {
            agreement = e.args['agreement']!;
            return e.args['reason'];
          }, 'reason')
          .equals('earlierMessagesNotSent'),
    );
    // Its own start takes the chat, once it listens.
    final hold = await call(agreement);
    check(hold.chatId).equals(chatId);
    hold.release();
    check(turns.temporary.isDeleted(chatId)).isFalse();

    // Over by the time it is about to hold the chat: nothing in it changed.
    final picked = turns.scopeOf(chatId)!.read(selectedModelProvider.notifier)
      ..set(await turns.modelForTurn(models[_By.direct]!));
    var asks = 0;
    await check(
      turns.holdForCall(
        chatId: chatId,
        model: models[_By.openWebUi],
        asked: turns.ask(chatId, wanted: () => ++asks == 1),
        earlierMessages: agreement,
      ),
    ).throws<RpcError>(
      (it) => it.has((e) => e.code, 'code').equals(ConduitErrorCodes.cancelled),
    );
    check(turns.scopeOf(chatId)!.read(selectedModelProvider)?.id)
        .equals(models[_By.direct]);
    picked.set(null);
  });

  test('an account that may not have temporary chats is not asked', () async {
    final chatId = await begunWith(_By.direct);
    final yes = await yesFor(chatId);
    Future<void> rights(Map<String, dynamic> permissions) async {
      owui.permissions = permissions;
      runtime.container.invalidate(userPermissionsProvider);
      await runtime.container.read(userPermissionsProvider.future);
    }

    final permitted = owui.permissions;
    addTearDown(() => rights(permitted));
    await rights({
      'chat': {'temporary': false},
    });
    final before = asked();
    for (final agreement in [null, yes]) {
      for (final start in <Future<Object?> Function()>[
        () => turns.send(
          SendTurn(
            model: models[_By.openWebUi],
            text: 'Egrets?',
            chatId: chatId,
            earlierMessages: agreement,
          ),
        ),
        () => turns.holdForCall(
          chatId: chatId,
          model: models[_By.openWebUi],
          earlierMessages: agreement,
        ),
      ]) {
        await check(start()).throws<RpcError>(
          (it) => it
              .has((e) => e.args['reason'], 'reason')
              .equals('temporaryChatCannotGoOn'),
        );
      }
    }
    check(asked()).deepEquals(before);
    check((await turns.readChat(chatId)).messages).length.equals(2);
    // With the Direct model it goes on.
    await ask(_By.direct, 'Egrets?', chatId);
  });

  for (final (first, next) in [
    (_By.direct, _By.openWebUi),
    (_By.openWebUi, _By.direct),
  ]) {
    test(
      'a Standard call on ${next.name} asks what ${first.name} was told, takes '
      'it along as it listens, and says its words there',
      () async {
        final container = runtime.container;
        final settings = container.read(appSettingsProvider.notifier);
        final mode = container.read(appSettingsProvider).voiceCallMode;
        addTearDown(() => settings.setVoiceCallMode(mode));
        await settings.setVoiceCallMode(VoiceCallMode.standard);
        final speech = SpeechService(
          container,
          events: events,
          voice: VoiceService(container),
        );
        final calls = CallsService(
          container,
          events: events,
          turns: turns,
          ports: runtime.calls,
          speech: speech,
        );
        addTearDown(() async {
          events.detach('call');
          await calls.dispose();
          await speech.dispose();
        });
        final window = CallWindow(events, calls, speech, name: 'call')
          ..holdSpeech = true;
        final chatId = await begunWith(first);
        final moved = remapWaits[chatId] = Completer<String>();
        // What is read aloud goes on while it is asked, and stops for the call.
        await speech.preview(const SpeechPreview(text: 'Low tide is at nine.'));
        await window.reaches(() => window.spoken.isNotEmpty);
        await check(
          calls.start(CallStart(chatId: chatId, model: models[next])),
        ).throws<RpcError>();
        check(window.speechStops).equals(0);
        await calls.start(
          CallStart(
            chatId: chatId,
            model: models[next],
            earlierMessages: await yesFor(chatId, next),
          ),
        );
        check(window.speechStops).equals(1);
        window.spoken.clear();
        await window.reaches(() => window.listens.isNotEmpty);
        check(window.listens).length.equals(1);
        // The account's goes on as another chat, a connection's as it is.
        final id = next == _By.openWebUi ? await moved.future : chatId;
        await window.reaches(() => window.last?.phase == CallPhase.listening);
        check(window.last!.chatId).equals(id);
        window.say(window.listens.single.listen, 'And egrets?');
        await window.reaches(() => window.spoken.isNotEmpty);
        check(
          next == _By.openWebUi
              ? _wordsOf(owui.chats.completions.last['messages'])
              : _wordsOf(provider.requests.last),
        ).deepEquals(['Herons?', _answer(first, 'Herons?'), 'And egrets?']);
        await calls.end();
      },
    );
  }

  test('Save Chat takes a message that waits along, and its Send goes out in '
      'the saved chat', () async {
    final chatId = await begunWith(_By.direct);
    final running = await turns.send(
      SendTurn(
        model: models[_By.direct],
        text: 'hold:rails Two',
        chatId: chatId,
      ),
    );
    turns.queueAdd(QueueAdd(chatId: chatId, text: 'Rails tonight?'));
    final scope = turns.scopeOf(chatId)!;
    final account = (await scope.read(modelsProvider.future))
        .firstWhere((model) => model.id == models[_By.openWebUi]);
    scope.read(isManualModelSelectionProvider.notifier).set(true);
    scope.read(selectedModelProvider.notifier).set(account);
    provider.release('rails');
    await endOf(running.assistantMessageId).future;
    await queueOf(chatId, (queue) => queue.admissionFailed);

    final saved = (await turns.saveTemporary(chatId)).chatId;
    check(TemporaryChats.isTemporary(saved)).isFalse();
    check(turns.queueGet(saved).drafts.map((draft) => draft.text))
        .deepEquals(['Rails tonight?']);
    // The windows are told once, and its session stays for what waits.
    check(remaps.where((remap) => remap.$1 == chatId))
        .deepEquals([(chatId, saved)]);
    check(turns.hasScope(saved)).isTrue();
    // A stored chat's request goes by its outbox, after its turn began.
    final asked = Completer<void>();
    owui.onRequest = (request) {
      if (request == 'POST /api/chat/completions' && !asked.isCompleted) {
        asked.complete();
      }
    };
    addTearDown(() => owui.onRequest = null);
    await turns.queueRetry(QueueRetry(id: saved));
    await queueOf(saved, (queue) => queue.drafts.isEmpty);
    await asked.future;
    await endOf(turns.openMessages(saved)!.last.id).future;
    await turns.settled(saved);
    // For a stored chat the server reads the messages itself.
    final request = owui.chats.completions.last;
    check((request['chat_id'], request['model']))
        .equals((saved, models[_By.openWebUi]));
    check(turns.openMessages(saved)!.map(_words)).contains('Rails tonight?');
  });

  // The core's gate before the batch, the daemon's own after it.
  for (final free in [0, 5, 12, 15, 20]) {
    test('a batch already on its way as its chat is saved, $free waits along, '
        'goes once the saved chat is stored here', () async {
      final chatId = await begunWith(_By.direct);
      final running = await turns.send(
        SendTurn(
          model: models[_By.direct],
          text: 'hold:wigeon$free Two',
          chatId: chatId,
        ),
      );
      turns.queueAdd(QueueAdd(chatId: chatId, text: 'Wigeon tonight?'));
      pausesFree = free;
      pauseHeld = Completer<void>();
      final pauses = holdPauses = Completer<void>();
      final reads = Completer<void>();
      addTearDown(() {
        holdPauses = owui.chats.holdChatReads = null;
        for (final held in [pauses, reads]) {
          if (!held.isCompleted) held.complete();
        }
      });
      provider.release('wigeon$free');
      await endOf(running.assistantMessageId).future;
      await pauseHeld.future;
      check(turns.queueGet(chatId).phase).equals(QueuePhase.admitting);
      final before = provider.requests.length;

      final saving = turns.saveTemporary(chatId);
      await pumpEventQueue();
      owui.chats
        ..holdChatReads = reads
        ..chatReadAsked = Completer<void>();
      holdPauses = null;
      pauses.complete();
      final saved = (await saving).chatId;
      await owui.chats.chatReadAsked.future;
      await pumpEventQueue(times: 500);
      check(provider.requests).length.equals(before);
      final waiting = turns.queueGet(saved);
      check(waiting.drafts.single.text).equals('Wigeon tonight?');
      check(waiting.phase).equals(QueuePhase.idle);
      check(waiting.admissionFailed).isFalse();

      reads.complete();
      await queueOf(saved, (queue) => queue.drafts.isEmpty);
      await endOf(turns.openMessages(saved)!.last.id).future;
      await turns.settled(saved);
      check(provider.requests).length.equals(before + 1);
    });
  }

  test('is saved with the model picked in it, not the one that answered '
      'last', () async {
    final picks = ModelsService(
      runtime.container,
      events: events,
      temporary: (read: turns.readTemporary, change: turns.inTemporary),
      scopeOf: turns.scopeOf,
    );
    addTearDown(picks.dispose);
    turns.pickedIn = picks.pickedIn;
    addTearDown(() => turns.pickedIn = null);
    Future<Object?> savedWith({_By? picked}) async {
      final chatId = await begunWith(_By.openWebUi);
      if (picked != null) await picks.select(models[picked]!, chatId: chatId);
      final saved = (await turns.saveTemporary(chatId)).chatId;
      return (owui.chats.stored[saved]!['chat'] as Map)['models'];
    }

    check(await savedWith()).isA<List>().deepEquals([models[_By.openWebUi]!]);
    check(await savedWith(picked: _By.direct))
        .isA<List>()
        .deepEquals([models[_By.direct]!]);
  });

  test('files held for a chat that was saved go when it is deleted', () async {
    final chatId = await begunWith(_By.direct);
    final before = held().length;
    await files.hold(
      name: 'rails.txt',
      bytes: utf8.encode('Rails at dusk.'),
      model: await turns.modelForTurn(models[_By.direct]!),
      chatId: chatId,
      chat: await turns.readChat(chatId),
    );
    final saved = (await turns.saveTemporary(chatId)).chatId;
    check(remaps.where((remap) => remap.$1 == chatId))
        .deepEquals([(chatId, saved)]);
    check(turns.hasScope(saved)).isFalse();
    check(held()).length.equals(before + 1);
    final released = Completer<void>();
    files.onReleased = (_) => released.complete();
    addTearDown(() => files.onReleased = null);
    // Another test's delete may have completed it.
    owui.chats.chatDeleteAsked = Completer<void>();
    final answer = owui.chats.holdChatDeletes = Completer<void>();
    await chats.delete(saved);
    await owui.chats.chatDeleteAsked.future;
    await files.release(const []);
    check(held(), because: 'the server may refuse').length.equals(before + 1);
    answer.complete();
    await released.future;
    await files.release(const []);
    check(held()).length.equals(before);
  });

  test('a new chat waits for the list that has its model, and is not begun on '
      'one that is offered no more', () async {
    final before = asked();
    for (final gone in ['sloe-model', 'hermes:agent:gone']) {
      await check(
        turns.send(SendTurn(model: gone, text: 'When is it low?')),
      ).throws<RpcError>(
        (it) => it
          ..has((e) => e.code, 'code').equals(ConduitErrorCodes.notFound)
          ..has((e) => e.args, 'args').deepEquals({'model': gone}),
      );
    }
    check(asked()).deepEquals(before);

    owui.models = const <String>['harbor-model', 'late-model'];
    addTearDown(() {
      owui.models = const <String>['harbor-model'];
      runtime.container.invalidate(modelsProvider);
    });
    runtime.container.invalidate(modelsProvider);
    final sent = await turns.send(
      const SendTurn(model: 'late-model', text: 'When is it low?'),
    );
    await endOf(sent.assistantMessageId).future;
    check(owui.chats.completions.last['model']).equals('late-model');
  });

  test('a comparison is offered the server\'s own models, and refused by the '
      'name of any other', () async {
    final listed = (await ModelsService(runtime.container).list()).models;
    check([
      for (final model in listed)
        if (model.comparable) model.id,
    ]).deepEquals([models[_By.openWebUi]!]);

    final own = models[_By.openWebUi]!;
    for (final others in [
      [models[_By.direct]!],
      [models[_By.apple]!, 'hermes:agent:gone'],
      ['sloe-model'],
    ]) {
      final before = asked();
      for (final compared in [
        [own, ...others],
        [...others, own],
      ]) {
        await check(
          turns.send(SendTurn(text: 'Which rope?', compareModels: compared)),
        ).throws<RpcError>(
          (it) => it.has((e) => e.args, 'args')
            ..['reason'].equals('modelUnavailable')
            ..['models'].equals(jsonEncode(others)),
        );
      }
      check(asked()).deepEquals(before);
    }
  });
}

/// What [by] answers to [question] here.
String _answer(_By by, String question) => switch (by) {
  _By.direct => 'Answer to: $question',
  _By.apple => 'Yes.',
  _By.openWebUi => 'The kettle is on.',
};

/// What [message] says.
String _words(ChatMessage message) => message.content.trim();

/// The words of every user's and assistant's message in [request], in order.
List<String> _wordsOf(Object? request) => switch (request) {
  {'role': 'user' || 'assistant', 'content': final String words} => [words],
  final Map<Object?, Object?> map => [
    for (final value in map.values) ..._wordsOf(value),
  ],
  final Iterable<Object?> list => [for (final item in list) ..._wordsOf(item)],
  _ => const [],
};
