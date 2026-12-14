@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:conduit_core/features/direct_connections/services/direct_model_registry.dart';
import 'package:conduit_markdown/conduit_markdown.dart' as md;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:conduit_services/conduit_services.dart';
import 'package:test/test.dart';

import 'support/mcp_fixture.dart';
import 'support/core.dart';
import 'support/thinking_openai.dart';
import 'support/window.dart';

/// The parsed answer on the wire: `turn.blocks` frames while a direct
/// connection thinks, calls an MCP tool and answers; `turn.finished` for
/// windows that do not show the chat; what a window that subscribes late is
/// sent; and the blocks `chats.get` carries, cached.
void main() {
  late Directory temporary;
  late CoreRuntime runtime;
  late McpFixture mcpServer;
  late ThinkingOpenAi provider;
  late EventBus events;
  late UiRequestsService ui;
  late TurnsService turns;
  late ChatsService chats;
  late String model;
  late String toolId;
  final windows = <String, List<EventEnvelope>>{};

  List<EventEnvelope> window(String id) =>
      windows.putIfAbsent(id, () => <EventEnvelope>[]);

  /// Completes once window `id` has received an envelope `test` accepts
  /// (one it already has included): an event milestone, never a poll.
  final waiting = <(String, bool Function(EventEnvelope), Completer<void>)>[];
  Future<void> received(String id, bool Function(EventEnvelope) test) {
    if (window(id).any(test)) return Future<void>.value();
    final done = Completer<void>();
    waiting.add((id, test, done));
    return done.future;
  }

  void open(String id) {
    window(id);
    events.attach(id, (envelope) {
      window(id).add(envelope);
      for (final (at, test, done) in [...waiting]) {
        if (at == id && test(envelope)) {
          waiting.removeWhere((w) => identical(w.$3, done));
          done.complete();
        }
      }
      // Every window allows the tool, as a person would.
      if (envelope.event == ConduitEvents.uiRequest) {
        final request = UiRequest.fromJson(envelope.payload);
        ui.respond(UiResponse(requestId: request.requestId, choice: 'allow'));
      }
    });
  }

  Iterable<EventEnvelope> of(String windowId, String event) =>
      window(windowId).where((envelope) => envelope.event == event);

  List<TurnBlocks> frames(String windowId) => [
    for (final envelope in of(windowId, ConduitEvents.turnBlocks))
      TurnBlocks.fromJson(envelope.payload),
  ];

  String kinds(TurnBlocks frame) =>
      frame.blocks.map((block) => block.kind.name).join(' ');

  Future<void> until(
    bool Function() condition, {
    Duration timeout = const Duration(seconds: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!condition()) {
      if (DateTime.now().isAfter(deadline)) fail('timed out waiting');
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  bool ended(String windowId, String messageId) => window(windowId).any(
    (envelope) =>
        (envelope.event == ConduitEvents.turnCompleted ||
            envelope.event == ConduitEvents.turnFailed) &&
        envelope.payload['messageId'] == messageId,
  );

  setUpAll(() async {
    temporary = Directory.systemTemp.createTempSync('turn-blocks-test');
    runtime = await startTestCore(temporary);
    mcpServer = await McpFixture.start(requiredToken: 'mcp-token');
    provider = await ThinkingOpenAi.start();
    final direct = DirectService(runtime.container);
    await direct.setHistory(localOnly: true);
    final saved = await direct.save(
      DirectConnectionEdit(
        name: 'Thinking',
        kind: DirectKind.openai,
        baseUrl: provider.baseUrl,
        manualModelIds: const <String>['thinking-model'],
      ),
    );
    model = DirectModelId.encode(saved.connections.single.id, 'thinking-model');
    final servers = await McpService(runtime.container).save(
      McpServerEdit(
        name: 'Fixture',
        endpoint: mcpServer.endpoint.toString(),
        auth: McpAuth.bearer,
        bearerToken: 'mcp-token',
      ),
    );
    toolId = 'local_mcp:${servers.servers.single.id}';
    events = EventBus();
    ui = UiRequestsService(events);
    turns = TurnsService(runtime.container, events, uiRequests: ui);
    chats = ChatsService(runtime.container, events: events);
  });

  tearDownAll(() async {
    await turns.dispose();
    chats.dispose();
    await provider.close();
    await mcpServer.close();
    await runtime.dispose();
    temporary.deleteSync(recursive: true);
  });

  setUp(windows.clear);

  test(
    'reasoning, then a tool call, then text, frame by frame; '
    'turn.finished reaches every window; a late window is caught up',
    () async {
      open('chat-window');
      open('bystander');
      subscribeWindow(events, turns, 'bystander', const <String>[]);
      // Each stage waits until the window has shown the one before. Frames
      // are coalesced at 60 Hz, and a busy machine's stalled event loop
      // would otherwise merge stages that follow each other closely.
      final toolCall = provider.toolCallGate = Completer<void>();
      final answer = provider.answerGate = Completer<void>();
      addTearDown(() {
        provider
          ..toolCallGate = null
          ..answerGate = null;
        if (!toolCall.isCompleted) toolCall.complete();
        if (!answer.isCompleted) answer.complete();
      });

      final accepted = await turns.send(
        SendTurn(model: model, text: 'When is high water?', toolIds: [toolId]),
      );
      subscribeWindow(events, turns, 'chat-window', <String>[accepted.chatId]);

      // A window that arrives while the answer is being written is sent the
      // answer so far, parsed.
      await until(
        () => frames('chat-window').any((f) => kinds(f).contains('reasoning')),
      );
      open('mid-window');
      subscribeWindow(events, turns, 'mid-window', <String>[accepted.chatId]);
      expect(of('mid-window', ConduitEvents.turnDelta), hasLength(1));
      final caughtUp = frames('mid-window').single;
      expect(caughtUp.messageId, accepted.assistantMessageId);
      expect(kinds(caughtUp), startsWith('reasoning'));

      // Thinking shows, then the tool call, then the text.
      bool thinkingFrame(TurnBlocks f) =>
          f.blocks.isNotEmpty &&
          f.blocks.first.kind == MessageBlockKind.reasoning &&
          f.blocks.first.pending == true;
      await until(() => frames('chat-window').any(thinkingFrame));
      toolCall.complete();
      await until(
        () => frames('chat-window').any((f) => kinds(f).contains('toolCalls')),
      );
      answer.complete();
      await until(() => ended('chat-window', accepted.assistantMessageId));
      final seen = frames('chat-window');
      for (final frame in seen) {
        expect(frame.chatId, accepted.chatId);
        expect(frame.messageId, accepted.assistantMessageId);
      }

      // Every frame is the answer so far, however many frames there were:
      // the start of reasoning, tool call, text, in that order, and never
      // fewer blocks than the frame before.
      final trail = seen.map(kinds).join('\n');
      const order = <String>['reasoning', 'toolCalls', 'text'];
      var grown = 0;
      for (final frame in seen) {
        final names = [for (final block in frame.blocks) block.kind.name];
        expect(names, order.take(names.length).toList(), reason: trail);
        expect(names.length, greaterThanOrEqualTo(grown), reason: trail);
        grown = names.length;
      }

      // The answer grew in order: thinking first, then the tool, then text,
      // each in frames of its own.
      int firstWith(bool Function(TurnBlocks frame) test) =>
          seen.indexWhere(test);
      final thinking = firstWith(thinkingFrame);
      final calling = firstWith((f) => kinds(f).contains('toolCalls'));
      final answering = firstWith((f) => kinds(f).contains('text'));
      expect(thinking, isNonNegative, reason: trail);
      expect(calling, greaterThan(thinking), reason: trail);
      expect(answering, greaterThan(calling), reason: trail);

      // The last frame is the whole answer, sent before the turn's end.
      final last = seen.last;
      expect(kinds(last), 'reasoning toolCalls text');
      final reasoning = last.blocks[0];
      expect(reasoning.done, isTrue);
      expect(reasoning.pending, isFalse);
      // The core writes reasoning as a quote, as Open WebUI does.
      expect(reasoning.body, '> ${ThinkingOpenAi.reasoning}');
      expect(reasoning.title, isNot(ReasoningTitle.thinking));
      final call = last.blocks[1].calls!.single;
      expect(call.name, contains('echo'));
      expect(call.done, isTrue);
      expect(call.arguments, contains('tide'));
      // Prose dollars are escaped for a plain markdown renderer.
      expect(last.blocks[2].markdown, startsWith('The tool says'));
      expect(last.blocks[2].markdown, endsWith(r'costs \$5.'));
      final names = window('chat-window').map((e) => e.event).toList();
      expect(
        names.lastIndexOf(ConduitEvents.turnBlocks),
        lessThan(names.indexOf(ConduitEvents.turnCompleted)),
      );

      // turn.finished went to every window, the bystander included, which
      // heard nothing about the chat itself.
      for (final windowId in <String>['chat-window', 'bystander']) {
        final finished = TurnFinished.fromJson(
          of(windowId, ConduitEvents.turnFinished).single.payload,
        );
        expect(finished.chatId, accepted.chatId);
        expect(finished.messageId, accepted.assistantMessageId);
        expect(finished.ok, isTrue);
        expect(finished.code, isNull);
      }
      expect(window('bystander').where((e) => e.scope != null), isEmpty);

      // A window that adds the chat after it finished is sent its final
      // blocks and its end.
      open('late-window');
      subscribeWindow(events, turns, 'late-window', <String>[accepted.chatId]);
      expect(window('late-window').map((e) => e.event), <String>[
        ConduitEvents.turnBlocks,
        ConduitEvents.turnCompleted,
      ]);
      expect(frames('late-window').single, last);
    },
  );

  test(
    'chats.get carries each answer\'s blocks and artifacts, parsed once',
    () async {
      // The answer ends with a page: its frames carry it once its fence has
      // closed, and so does the stored copy.
      provider.answerTail = '\n\n```html\n<p>Tide chart</p>\n```';
      addTearDown(() => provider.answerTail = '');
      open('chat-window');
      final accepted = await turns.send(
        SendTurn(model: model, text: 'And low water?', toolIds: [toolId]),
      );
      subscribeWindow(events, turns, 'chat-window', <String>[accepted.chatId]);
      // The answer's end reaches the window, then its chat settles.
      await received(
        'chat-window',
        (e) =>
            e.event == ConduitEvents.turnCompleted &&
            e.payload['messageId'] == accepted.assistantMessageId,
      );
      await turns.settled(accepted.chatId);

      final missesBefore = chats.blocks.misses;
      final detail = (await chats.get(accepted.chatId))!;
      final question = detail.messages.firstWhere((m) => m.role == 'user');
      final answer = detail.messages.firstWhere(
        (m) => m.id == accepted.assistantMessageId,
      );
      expect(question.blocks, isEmpty);
      expect(question.answer, isNull);
      expect(question.questionActions, ['edit', 'copy', 'delete']);
      expect(answer.questionActions, isNull);
      final presentation = answer.answer!;
      expect(presentation.displayName, isNotEmpty);
      expect(presentation.canRegenerate, isTrue);
      final actions = presentation.footerActions;
      expect(
        actions.map((a) => a.id),
        containsAllInOrder(['copy', 'tts', 'regenerate', 'share', 'delete']),
      );
      expect(actions.firstWhere((a) => a.id == 'tts').enabled, isFalse);
      // The blocks follow the stored copy, which keeps a direct answer's
      // reasoning beside its tool call and text (fix/direct-reasoning-persist),
      // so reopening shows what the live turn ended on.
      expect(answer.blocks.map((b) => b.kind), <MessageBlockKind>[
        MessageBlockKind.reasoning,
        MessageBlockKind.toolCalls,
        MessageBlockKind.text,
      ]);
      expect(
        answer.blocks.map((b) => b.kind),
        frames('chat-window').last.blocks.map((b) => b.kind),
      );
      expect(answer.blocks.last, frames('chat-window').last.blocks.last);
      expect(chats.blocks.misses, greaterThan(missesBefore));

      final page = ArtifactDto(
        kind: ArtifactKindDto.html,
        content: md.artifactPage((html: '<p>Tide chart</p>', css: '', js: '')),
      );
      expect(frames('chat-window').last.artifacts, [page]);
      // The block opened a word before it closed: no frame showed it half.
      for (final frame in frames('chat-window')) {
        expect(frame.artifacts, anyOf(isEmpty, [page]));
      }
      expect(question.artifacts, isEmpty);
      expect(answer.artifacts, [page]);
      // A Direct chat: the account's switch is not the one that applies.
      expect(detail.abilities.openWebUi, isFalse);

      // Opening it again parses nothing.
      final hitsBefore = chats.blocks.hits;
      final missesAfterFirst = chats.blocks.misses;
      final again = (await chats.get(accepted.chatId))!;
      expect(chats.blocks.misses, missesAfterFirst);
      expect(chats.blocks.hits, greaterThan(hitsBefore));
      expect(
        again.messages
            .firstWhere((m) => m.id == accepted.assistantMessageId)
            .blocks,
        answer.blocks,
      );
    },
  );

  test('a failed turn tells every window, with its code', () async {
    open('chat-window');
    open('bystander');
    subscribeWindow(events, turns, 'bystander', const <String>[]);
    final accepted = await turns.send(SendTurn(model: model, text: 'fail'));
    subscribeWindow(events, turns, 'chat-window', <String>[accepted.chatId]);
    await until(() => of('bystander', ConduitEvents.turnFinished).isNotEmpty);
    final finished = TurnFinished.fromJson(
      of('bystander', ConduitEvents.turnFinished).single.payload,
    );
    expect(finished.chatId, accepted.chatId);
    expect(finished.messageId, accepted.assistantMessageId);
    expect(finished.ok, isFalse);
    expect(finished.code, ConduitErrorCodes.serverError);
    expect(window('bystander').where((e) => e.scope != null), isEmpty);
    // The chat's own window hears why, and the final blocks first: the
    // error banner.
    await until(() => ended('chat-window', accepted.assistantMessageId));
    expect(of('chat-window', ConduitEvents.turnFailed), hasLength(1));
    final last = frames('chat-window').last;
    expect(last.blocks.last.kind, MessageBlockKind.error);
    expect(last.blocks.last.error, contains('scripted refusal'));
  });

  test('in-flight streaming parse coalesces and never emits after completion or dispose', () async {
    // Use a milestone-driven SSE fixture with no artificial word delays so
    // every ordering invariant below is synchronized strictly on stream and
    // parser gates.
    final stepped = await _SteppedSseOpenAi.start();
    addTearDown(stepped.close);
    final steppedSaved = await DirectService(runtime.container).save(
      DirectConnectionEdit(
        name: 'Stepped',
        kind: DirectKind.openai,
        baseUrl: stepped.baseUrl,
        manualModelIds: const <String>['stepped-model'],
      ),
    );
    final steppedModel = DirectModelId.encode(
      steppedSaved.connections.last.id,
      'stepped-model',
    );

    String blockText(TurnBlocks frame) => frame.blocks
        .where((b) => b.kind == MessageBlockKind.text)
        .map((b) => b.markdown ?? '')
        .join('\n');

    final gated = _GatedBlockParser();
    final isolatedEvents = EventBus();
    final isolatedTurns = TurnsService(
      runtime.container,
      isolatedEvents,
      blockParser: gated,
    );
    final seen = <EventEnvelope>[];
    final completed = Completer<void>();
    isolatedEvents.attach('w1', (envelope) {
      seen.add(envelope);
      if (envelope.event == ConduitEvents.turnCompleted &&
          !completed.isCompleted) {
        completed.complete();
      }
    });
    addTearDown(() async {
      gated.releaseAll();
      await isolatedTurns.dispose();
      await gated.dispose();
    });

    final stream1Future = stepped.nextStream();
    final accepted = await isolatedTurns.send(
      SendTurn(model: steppedModel, text: 'Coalesce and finish'),
    );
    subscribeWindow(isolatedEvents, isolatedTurns, 'w1', <String>[
      accepted.chatId,
    ]);
    final stream1 = await stream1Future;

    // Hold the first intermediate streaming parse while the turn runs to
    // completion: no second intermediate parse should queue concurrently, and
    // releasing the stale parse after completion must emit nothing.
    await stream1.send('First ');
    final firstStream = await gated.firstStreamingStarted.future;
    expect(gated.maxConcurrentStreaming, 1);

    await stream1.send('second.');
    await stream1.finish();
    await completed.future;

    final countAtCompletion = seen.length;
    final eventsAtCompletion = seen.map((e) => e.event).toList();
    expect(
      eventsAtCompletion.lastIndexOf(ConduitEvents.turnBlocks),
      lessThan(eventsAtCompletion.indexOf(ConduitEvents.turnCompleted)),
    );

    // Release the held intermediate parse now that the turn has completed.
    firstStream.complete();
    await gated.firstStreamingFinished.future;
    await Future<void>.microtask(() {});
    expect(seen.length, countAtCompletion);
    expect(gated.maxConcurrentStreaming, 1);
    expect(gated.releasedStreams, isNotEmpty);

    // Second turn: hold an intermediate parse across dispose() and verify
    // releasing it afterward emits nothing.
    final gated2 = _GatedBlockParser();
    final disposeEvents = EventBus();
    final disposeTurns = TurnsService(
      runtime.container,
      disposeEvents,
      blockParser: gated2,
    );
    final seen2 = <EventEnvelope>[];
    disposeEvents.attach('w2', seen2.add);
    addTearDown(() async {
      gated2.releaseAll();
      await disposeTurns.dispose();
      await gated2.dispose();
    });

    final stream2Future = stepped.nextStream();
    final accepted2 = await disposeTurns.send(
      SendTurn(model: steppedModel, text: 'Hold across dispose'),
    );
    subscribeWindow(disposeEvents, disposeTurns, 'w2', <String>[
      accepted2.chatId,
    ]);
    final stream2 = await stream2Future;
    await stream2.send('Still streaming');
    final heldDuringDispose = await gated2.firstStreamingStarted.future;

    await disposeTurns.dispose();
    final countAfterDispose = seen2.length;
    heldDuringDispose.complete();
    await gated2.firstStreamingFinished.future;
    await Future<void>.microtask(() {});
    expect(seen2.length, countAfterDispose);
    await stream2.finish();

    // Third turn: while parse #1 for "Alpha " is held, "Beta" arrives. A late
    // catch-up window must receive blocks for "Alpha Beta" (not stale "Alpha "),
    // releasing parse #1 must not emit "Alpha " backward, and the already-
    // subscribed window must still receive parsed blocks for "Alpha Beta".
    final gated3 = _GatedBlockParser();
    final catchUpEvents = EventBus();
    final catchUpTurns = TurnsService(
      runtime.container,
      catchUpEvents,
      blockParser: gated3,
    );
    final seenExisting = <EventEnvelope>[];
    final seenCatchUp = <EventEnvelope>[];
    final sawBetaDelta = Completer<void>();
    final sawExistingBetaBlocks = Completer<void>();
    catchUpEvents.attach('w3-existing', (envelope) {
      seenExisting.add(envelope);
      if (envelope.event == ConduitEvents.turnDelta &&
          TurnDelta.fromJson(envelope.payload).text == 'Alpha Beta' &&
          !sawBetaDelta.isCompleted) {
        sawBetaDelta.complete();
      }
      if (envelope.event == ConduitEvents.turnBlocks &&
          blockText(TurnBlocks.fromJson(envelope.payload)).contains('Beta') &&
          !sawExistingBetaBlocks.isCompleted) {
        sawExistingBetaBlocks.complete();
      }
    });
    catchUpEvents.attach('w3-late', seenCatchUp.add);
    addTearDown(() async {
      gated3.releaseAll();
      await catchUpTurns.dispose();
      await gated3.dispose();
    });

    final stream3Future = stepped.nextStream();
    final accepted3 = await catchUpTurns.send(
      SendTurn(model: steppedModel, text: 'Catch-up freshness and epoch'),
    );
    // Subscribe w3-existing directly on the bus without calling progressBlocks()
    // so w3-late is the first catch-up parse while parse #1 is held.
    catchUpEvents.subscribe(
      'w3-existing',
      EventSubscription(scopes: <String>[accepted3.chatId]),
    );
    final stream3 = await stream3Future;
    await stream3.send('Alpha ');
    final supersededParse = await gated3.firstStreamingStarted.future;

    await stream3.send('Beta');
    await sawBetaDelta.future;

    subscribeWindow(catchUpEvents, catchUpTurns, 'w3-late', <String>[
      accepted3.chatId,
    ]);
    final lateFrames = seenCatchUp
        .where((e) => e.event == ConduitEvents.turnBlocks)
        .map((e) => TurnBlocks.fromJson(e.payload))
        .toList();
    expect(lateFrames, hasLength(1));
    expect(blockText(lateFrames.single), contains('Alpha Beta'));

    // Release the older worker parse: it must not emit "Alpha " backward, and
    // it must reschedule so w3-existing receives "Alpha Beta" blocks.
    supersededParse.complete();
    await gated3.firstStreamingFinished.future;
    await sawExistingBetaBlocks.future;
    final allFramesAfter = <TurnBlocks>[
      for (final e in <EventEnvelope>[...seenExisting, ...seenCatchUp])
        if (e.event == ConduitEvents.turnBlocks) TurnBlocks.fromJson(e.payload),
    ];
    expect(
      allFramesAfter.every((f) => blockText(f).contains('Alpha Beta')),
      isTrue,
    );
    await stream3.finish();

    // Fourth turn: if a held streaming parse throws while a newer snapshot is
    // pending (blocksReschedule), the error path still schedules and publishes
    // the newer snapshot.
    final gated4 = _GatedBlockParser(failFirst: true);
    final errorEvents = EventBus();
    final errorTurns = TurnsService(
      runtime.container,
      errorEvents,
      blockParser: gated4,
    );
    final sawRetryDelta = Completer<void>();
    final sawRecoveredBlocks = Completer<TurnBlocks>();
    errorEvents.attach('w4', (envelope) {
      if (envelope.event == ConduitEvents.turnDelta &&
          TurnDelta.fromJson(envelope.payload).text == 'One Two' &&
          !sawRetryDelta.isCompleted) {
        sawRetryDelta.complete();
      }
      if (envelope.event == ConduitEvents.turnBlocks &&
          !sawRecoveredBlocks.isCompleted) {
        sawRecoveredBlocks.complete(TurnBlocks.fromJson(envelope.payload));
      }
    });
    addTearDown(() async {
      gated4.releaseAll();
      await errorTurns.dispose();
      await gated4.dispose();
    });

    final stream4Future = stepped.nextStream();
    final accepted4 = await errorTurns.send(
      SendTurn(model: steppedModel, text: 'Error reschedules pending'),
    );
    errorEvents.subscribe(
      'w4',
      EventSubscription(scopes: <String>[accepted4.chatId]),
    );
    final stream4 = await stream4Future;
    await stream4.send('One ');
    final failingParse = await gated4.firstStreamingStarted.future;

    await stream4.send('Two');
    await sawRetryDelta.future;

    failingParse.complete();
    await gated4.firstStreamingFinished.future;
    final recovered = await sawRecoveredBlocks.future;
    expect(blockText(recovered), contains('One Two'));
    await stream4.finish();
  });
}

/// A deterministic [BlockParser] that holds the first intermediate streaming
/// parse on a [Completer] while letting final (`release: true`) parses pass.
final class _GatedBlockParser implements BlockParser {
  _GatedBlockParser({this.failFirst = false});

  final bool failFirst;
  final InlineBlockParser _inner = InlineBlockParser();
  final Completer<Completer<void>> firstStreamingStarted =
      Completer<Completer<void>>();
  final Completer<void> firstStreamingFinished = Completer<void>();
  final List<Completer<void>> _gates = <Completer<void>>[];
  final List<int> releasedStreams = <int>[];
  int _inFlightStreaming = 0;
  int maxConcurrentStreaming = 0;

  void releaseAll() {
    for (final gate in _gates) {
      if (!gate.isCompleted) gate.complete();
    }
  }

  @override
  bool get isClosed => _inner.isClosed;

  @override
  Future<List<ParsedBlocks>> parseBatch(List<BatchBlockItem> items) =>
      _inner.parseBatch(items);

  @override
  Future<ParsedBlocks> parseStream(StreamBlockRequest request) async {
    if (request.release) {
      releasedStreams.add(request.streamId);
      return _inner.parseStream(request);
    }
    _inFlightStreaming++;
    if (_inFlightStreaming > maxConcurrentStreaming) {
      maxConcurrentStreaming = _inFlightStreaming;
    }
    var heldFirst = false;
    try {
      if (!firstStreamingStarted.isCompleted) {
        heldFirst = true;
        final gate = Completer<void>();
        _gates.add(gate);
        firstStreamingStarted.complete(gate);
        await gate.future;
        if (failFirst) {
          throw StateError('simulated streaming parse failure');
        }
      }
      return await _inner.parseStream(request);
    } finally {
      _inFlightStreaming--;
      if (heldFirst && !firstStreamingFinished.isCompleted) {
        firstStreamingFinished.complete();
      }
    }
  }

  @override
  void releaseStream(int streamId) {
    releasedStreams.add(streamId);
    _inner.releaseStream(streamId);
  }

  @override
  void close() {
    releaseAll();
    _inner.close();
  }

  @override
  Future<void> dispose() async {
    releaseAll();
    await _inner.dispose();
  }
}

/// Gate-driven OpenAI SSE fixture with zero wall-clock delays.
final class _SteppedSseOpenAi {
  _SteppedSseOpenAi._(this._server);

  final HttpServer _server;
  final List<Completer<_SteppedSseStream>> _waiters =
      <Completer<_SteppedSseStream>>[];
  final List<_SteppedSseStream> _streams = <_SteppedSseStream>[];

  String get baseUrl => 'http://127.0.0.1:${_server.port}/v1';

  static Future<_SteppedSseOpenAi> start() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final fixture = _SteppedSseOpenAi._(server);
    server.listen((request) => unawaited(fixture._handle(request)));
    return fixture;
  }

  Future<_SteppedSseStream> nextStream() {
    final waiter = Completer<_SteppedSseStream>();
    _waiters.add(waiter);
    return waiter.future;
  }

  Future<void> close() async {
    for (final stream in _streams) {
      await stream.finish();
    }
    await _server.close(force: true);
  }

  Future<void> _handle(HttpRequest request) async {
    final response = request.response;
    if (request.uri.path.endsWith('/models')) {
      await request.drain<void>();
      response.headers.contentType = ContentType.json;
      response.write(
        jsonEncode(<String, dynamic>{
          'data': [
            {'id': 'stepped-model', 'object': 'model'},
          ],
        }),
      );
      await response.close();
      return;
    }
    await request.drain<void>();
    response.headers.contentType = ContentType(
      'text',
      'event-stream',
      charset: 'utf-8',
    );
    response.bufferOutput = false;
    final stream = _SteppedSseStream(response);
    _streams.add(stream);
    if (_waiters.isNotEmpty) {
      _waiters.removeAt(0).complete(stream);
    }
    await stream._done.future;
  }
}

final class _SteppedSseStream {
  _SteppedSseStream(this._response);

  final HttpResponse _response;
  final Completer<void> _done = Completer<void>();
  bool _sentRole = false;
  bool _closed = false;

  Future<void> send(String content) async {
    if (_closed) return;
    try {
      _response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'c',
          'object': 'chat.completion.chunk',
          'choices': [
            {
              'index': 0,
              'delta': <String, dynamic>{if (!_sentRole) 'role': 'assistant', 'content': content},
              'finish_reason': null,
            },
          ],
        })}\n\n',
      );
      _sentRole = true;
      await _response.flush();
    } on Object {
      // Client disconnected (e.g. dispose test).
    }
  }

  Future<void> finish() async {
    if (_closed) return;
    _closed = true;
    try {
      _response.write(
        'data: ${jsonEncode(<String, dynamic>{
          'id': 'c',
          'object': 'chat.completion.chunk',
          'choices': [
            {'index': 0, 'delta': const <String, dynamic>{}, 'finish_reason': 'stop'},
          ],
        })}\n\n',
      );
      _response.write('data: [DONE]\n\n');
      // Not awaited: a client that went away mid-stream (a turn stopped by
      // a dispose) can leave the close pending for good.
      unawaited(_response.close().then<void>((_) {}, onError: (Object _) {}));
    } on Object {
      // Client disconnected.
    } finally {
      if (!_done.isCompleted) _done.complete();
    }
  }
}
