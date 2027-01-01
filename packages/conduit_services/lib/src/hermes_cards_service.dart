import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show
        HermesDecisionAnswerOutcome,
        HermesPendingDecision,
        hermesDecisionsAskTheSame,
        answerHermesDecision,
        answerableHermesDecisionOf;
import 'package:conduit_core/features/hermes/models/hermes_background_work.dart'
    as core;
import 'package:conduit_core/features/hermes/models/hermes_clarify_form.dart';
import 'package:conduit_core/features/hermes/models/hermes_context_usage.dart'
    as core;
import 'package:conduit_core/features/hermes/models/hermes_queued_turn.dart'
    as core;
import 'package:conduit_core/features/hermes/models/hermes_run_event.dart'
    show HermesDecisionKind;
import 'package:conduit_core/features/hermes/models/hermes_side_task.dart'
    as core;
import 'package:conduit_core/features/hermes/models/hermes_todo.dart';
import 'package:conduit_core/features/hermes/providers/hermes_background_work_providers.dart'
    hide HermesSubagentRef;
import 'package:conduit_core/features/hermes/providers/hermes_context_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_todo_providers.dart';
import 'package:conduit_core/features/hermes/providers/hermes_working_directory_providers.dart';
import 'package:conduit_core/features/hermes/services/hermes_backend_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart';
import 'package:conduit_core/features/hermes/services/hermes_reach_wait.dart'
    show hermesOutOfReach;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart'
    show TailscaleRouteRefused, refusingAlways;
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeConversationProvider;
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_core/utils/unicode_prefix.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';
import 'package:uuid/uuid.dart';

import 'event_bus.dart';
import 'hermes_connection.dart';
import 'hermes_service.dart' show hermesSessionOf;
import 'hermes_words.dart';
import 'ui_requests_service.dart';

/// Opens (or joins) the live scope of a chat and keeps it open until
/// [ScopeRelease] is called as many times.
typedef ScopeHold = Future<ProviderContainer> Function(String chatId);
typedef ScopeRelease = void Function(String chatId);

/// The Hermes agent's cards in a chat, over the core's providers:
///
/// * **Work** (`hermes.work.*`): a window showing a Hermes chat watches it,
///   which holds the chat's scope open and listens there to what mobile's
///   chat screen watches -- the background work list (subagents and
///   processes, polled while anything runs), the plan, the working
///   directory, and the output of the subagent the window reads. Every
///   change goes out as `hermes.work.changed`, scoped to the chat. Steer,
///   Stop and Kill go through the same controller mobile's sheet uses.
/// * **Context** (`hermes.context.*`): the chat's context window and usage
///   report, and Compact Now.
/// * **Decisions** (`hermes.decisions.*`): a clarify form, a sudo password,
///   a secret or an MCP set-up the agent is waiting on goes to every window
///   as a `ui.request` (docked above the composer), and is answered with
///   `hermes.decisions.answer` through the core's [answerHermesDecision],
///   which waits for Hermes to take it. A question that goes away (answered
///   elsewhere, expired) settles its card. One in the chat the phone app has
///   open is asked by the turns that follow it ([askAppChat]), and waits
///   for a person as the app's own card does.
/// * **Queue** (`hermes.work.editQueued`, `hermes.work.removeQueued`): the
///   turns waiting behind the running one come with the work, as the
///   gateway lists them ([HermesDesktopQueue]); nothing is kept here in
///   their place. An edit or a removal answers with what the gateway did,
///   and is refused once another Hermes connection is in use.
final class HermesCardsService {
  HermesCardsService(
    this._container,
    this._events, {
    required ScopeHold hold,
    required ScopeRelease release,
    UiRequestsService? uiRequests,
    HermesConnectionKey? connection,
  }) : _hold = hold,
       _release = release,
       _uiRequests = uiRequests,
       _connection = connection ?? HermesConnectionKey(_container);

  final ProviderContainer _container;
  final EventBus _events;
  final ScopeHold _hold;
  final ScopeRelease _release;
  final UiRequestsService? _uiRequests;
  final HermesConnectionKey _connection;

  // ---------------------------------------------------------------------------
  // hermes.work.*
  // ---------------------------------------------------------------------------

  final Map<String, _Watch> _watches = <String, _Watch>{};
  final Map<String, Future<_Watch>> _opening = <String, Future<_Watch>>{};

  /// Each window's last `hermes.work.watch` of a chat, by window and chat: a
  /// watch that ends opening after an unwatch, or after a newer watch, of
  /// the same chat from the same window is not that window's any more.
  final Map<(String, String), int> _asked = <(String, String), int>{};
  int _asks = 0;

  /// Calls waiting for a chat's watch to open: one that is let go is not
  /// closed while another still waits for it.
  final Map<String, int> _waiting = <String, int>{};

  /// Starts (or goes on) following [request]'s chat for the window
  /// [sessionId], and answers with its work as it stands.
  Future<HermesWork> watch(String sessionId, HermesWorkWatch request) async {
    final chatId = request.chatId;
    final asked = _asked[(sessionId, chatId)] = ++_asks;
    _waiting[chatId] = (_waiting[chatId] ?? 0) + 1;
    final _Watch watch;
    try {
      watch = await _watchFor(chatId);
    } finally {
      final left = _waiting[chatId]! - 1;
      if (left == 0) {
        _waiting.remove(chatId);
      } else {
        _waiting[chatId] = left;
      }
    }
    if (_asked[(sessionId, chatId)] != asked) {
      // Unwatched (or watched again) while it opened: the window is not
      // registered, and a watch no window has is closed unless another call
      // still waits for it.
      final work = _snapshot(watch);
      if (watch.windows.isEmpty && !_waiting.containsKey(chatId)) {
        _close(watch);
      }
      return work;
    }
    // A window that starts showing the chat reads its queue again: the read
    // attaches the chat on the gateway anew, so a queue whose changes
    // stopped reaching this client (no error says so) is read afresh.
    final opened = !watch.windows.containsKey(sessionId);
    watch.windows[sessionId] = request.subagentId;
    _followOutput(watch, request.subagentId);
    if (opened) {
      _readQueue(watch, _container.read(hermesApiServiceProvider), force: true);
    }
    final work = _snapshot(watch);
    watch.last = work;
    return work;
  }

  Future<_Watch> _watchFor(String chatId) async {
    final existing = _watches[chatId];
    if (existing != null) return existing;
    final opening = _opening[chatId];
    if (opening != null) return opening;
    final future = () async {
      final held = await _scopeFor(chatId);
      final container = held ?? _container;
      final watch = _Watch(chatId, container, held: held != null);
      if (held == null) {
        // The app's open chat, read over the root, which outlives it: the
        // watch ends when the app opens another chat.
        watch.subscriptions.add(
          _container.listen<Conversation?>(activeConversationProvider, (
            _,
            next,
          ) {
            if (next?.id != chatId) _close(watch);
          }),
        );
      }
      watch.subscriptions.addAll(<ProviderSubscription<Object?>>[
        container.listen<core.HermesBackgroundWork?>(
          hermesBackgroundWorkProvider,
          (_, _) => _changed(watch),
        ),
        container.listen<AsyncValue<HermesTodoState?>>(
          hermesActiveTodoProvider,
          (_, _) => _changed(watch),
        ),
        container.listen<AsyncValue<String?>>(
          hermesActiveWorkingDirectoryProvider,
          (_, _) => _changed(watch),
        ),
        // The session the chat continues: a subagent's output is read
        // under it, so a new one re-reads it.
        container.listen<String?>(hermesOpenSessionIdProvider, (_, _) {
          _followOutput(watch, watch.outputFor, force: true);
          _changed(watch);
        }),
      ]);
      // Side task changes come from the connection's service, which a
      // connection change replaces.
      void followSideTasks(HermesBackendService? service) {
        unawaited(watch.sideTasks?.cancel());
        unawaited(watch.queueChanges?.cancel());
        watch.sideTasks = null;
        watch.queueChanges = null;
        watch.queueSettled = null;
        final sessionId = hermesSessionOf(chatId);
        if (service is HermesDesktopApiService && sessionId != null) {
          watch.sideTasks = service.sideTaskChanges.listen((changed) {
            if (service.isSameChat(sessionId, changed)) _changed(watch);
          });
          watch.queueChanges = service.queueChanges.listen((changed) {
            if (!service.isSameChat(sessionId, changed)) return;
            // Changed, or to be read again (the socket went).
            watch.queueSettled = null;
            watch.queueGeneration++;
            _changed(watch);
          });
        }
      }

      followSideTasks(_container.read(hermesApiServiceProvider));
      watch.subscriptions.add(
        _container.listen<HermesBackendService?>(hermesApiServiceProvider, (
          previous,
          next,
        ) {
          if (identical(previous, next)) return;
          followSideTasks(next);
          _changed(watch);
        }),
      );
      _watches[chatId] = watch;
      return watch;
    }();
    _opening[chatId] = future;
    try {
      return await future;
    } finally {
      _opening.remove(chatId);
    }
  }

  /// [chatId]'s live scope, held; null for the app's open chat (the phone's),
  /// which is served over the root and which no window may hold
  /// (`appChat`): its watch reads the root instead.
  Future<ProviderContainer?> _scopeFor(String chatId) async {
    try {
      return await _hold(chatId);
    } on RpcError catch (error) {
      if (error.code != ConduitErrorCodes.unsupported ||
          error.args['reason'] != 'appChat' ||
          _container.read(activeConversationProvider)?.id != chatId) {
        rethrow;
      }
      return null;
    }
  }

  /// Stops following [chatId] for the window [sessionId].
  OkResult unwatch(String sessionId, String chatId) {
    _asked.remove((sessionId, chatId));
    final watch = _watches[chatId];
    if (watch == null || !watch.windows.containsKey(sessionId)) {
      return const OkResult(ok: false);
    }
    watch.windows.remove(sessionId);
    _afterWindowLeft(watch);
    return const OkResult(ok: true);
  }

  /// One fewer window watches [watch]: closed when none is left, else the
  /// output read is another window's.
  void _afterWindowLeft(_Watch watch) {
    if (watch.windows.isEmpty) {
      _close(watch);
    } else {
      _followOutput(watch, watch.windows.values.last);
      _changed(watch);
    }
  }

  /// A window went away: it watches nothing any more.
  void forgetWindow(String sessionId) {
    _asked.removeWhere((key, _) => key.$1 == sessionId);
    for (final watch in _watches.values.toList()) {
      if (!watch.windows.containsKey(sessionId)) continue;
      watch.windows.remove(sessionId);
      _afterWindowLeft(watch);
    }
  }

  void _close(_Watch watch) {
    if (_watches[watch.chatId] != watch) return;
    _watches.remove(watch.chatId);
    for (final subscription in watch.subscriptions) {
      subscription.close();
    }
    watch.output?.close();
    unawaited(watch.sideTasks?.cancel());
    unawaited(watch.queueChanges?.cancel());
    watch.closed = true;
    if (watch.held) _release(watch.chatId);
  }

  /// Reads [subagentId]'s output with the work (none for null). Asked again
  /// for one that couldn't be read, it is read anew.
  void _followOutput(_Watch watch, String? subagentId, {bool force = false}) {
    if (!force && watch.outputFor == subagentId && watch.output != null) {
      final storedId = watch.container.read(hermesOpenSessionIdProvider);
      if (watch.output!.read().failed &&
          storedId != null &&
          subagentId != null) {
        watch.container.invalidate(
          hermesSubagentTailProvider((
            storedId: storedId,
            subagentId: subagentId,
          )),
        );
      }
      return;
    }
    watch.output?.close();
    watch.output = null;
    watch.outputFor = subagentId;
    if (subagentId == null) return;
    final storedId = watch.container.read(hermesOpenSessionIdProvider);
    if (storedId == null) return;
    watch.output = watch.container.listen<HermesSubagentTailView>(
      hermesSubagentTailProvider((storedId: storedId, subagentId: subagentId)),
      (_, _) => _changed(watch),
    );
  }

  /// Sends the chat's work once whatever changed together has.
  void _changed(_Watch watch) {
    if (watch.scheduled || watch.closed) return;
    watch.scheduled = true;
    scheduleMicrotask(() {
      watch.scheduled = false;
      if (watch.closed) return;
      final work = _snapshot(watch);
      if (work == watch.last) return;
      watch.last = work;
      _events.emit(
        ConduitEventSpecs.hermesWorkChanged,
        work,
        scope: watch.chatId,
      );
    });
  }

  /// Reads the chat's queue from the gateway when it is not listed on the
  /// socket in use, once per change: a gateway that lists no queues, or a
  /// read that failed, is not asked again until the queue or the
  /// connection changes.
  void _readQueue(
    _Watch watch,
    HermesBackendService? service, {
    bool force = false,
  }) {
    final sessionId = hermesSessionOf(watch.chatId);
    if (service is! HermesDesktopApiService ||
        sessionId == null ||
        _connection.isElsewhere(sessionId) ||
        watch.closed ||
        identical(watch.queueReading, service) ||
        (!force &&
            (identical(watch.queueSettled, service) ||
                service.queueIsListed(sessionId)))) {
      return;
    }
    watch.queueReading = service;
    final generation = watch.queueGeneration;
    unawaited(
      service
          .readQueue(sessionId)
          .then<void>(
            (_) {},
            onError: (Object error) =>
                DebugLogger.warning('queue-read-failed', scope: 'hermes/work'),
          )
          .whenComplete(() {
            if (!identical(watch.queueReading, service)) return;
            watch.queueReading = null;
            // A change heard while the read was out (the socket went) is
            // newer than the read: it is read again, never settled.
            if (!service.queueIsListed(sessionId) &&
                generation == watch.queueGeneration) {
              watch.queueSettled = service;
            }
            _changed(watch);
          }),
    );
  }

  HermesWork _snapshot(_Watch watch) {
    final container = watch.container;
    final work = container.read(hermesBackgroundWorkProvider);
    final plan = container.read(hermesActiveTodoProvider).value;
    final directory = container
        .read(hermesActiveWorkingDirectoryProvider)
        .value;
    final subagentId = watch.outputFor;
    final output = watch.output?.read();
    final service = _container.read(hermesApiServiceProvider);
    final sessionId = hermesSessionOf(watch.chatId);
    final sideTasks = service is HermesDesktopApiService && sessionId != null
        ? service.sideTasksFor(sessionId)
        : const <core.HermesSideTask>[];
    final queue = service is HermesDesktopApiService && sessionId != null
        ? service.queuedTurnsFor(sessionId)
        : null;
    _readQueue(watch, service);
    return HermesWork(
      chatId: watch.chatId,
      loaded: work != null,
      subagents: <HermesSubagentDto>[
        for (final subagent in work?.subagents ?? const <core.HermesSubagent>[])
          HermesSubagentDto(
            id: subagent.id,
            goal: subagent.goal,
            parentId: subagent.parentId,
            depth: subagent.depth,
            model: subagent.model,
            startedAtMs: subagent.startedAt?.millisecondsSinceEpoch,
            status: subagent.status,
            running: subagent.running,
            toolCount: subagent.toolCount,
            lastTool: subagent.lastTool,
            acceptingSteer: subagent.acceptingSteer,
          ),
      ],
      processes: <HermesProcessDto>[
        for (final process
            in work?.processes ?? const <core.HermesBackgroundProcess>[])
          HermesProcessDto(
            id: process.id,
            command: process.command,
            running: process.running,
            startedAtMs: process.startedAt?.millisecondsSinceEpoch,
            exitCode: process.exitCode,
            output: process.output,
          ),
      ],
      plan: plan == null || plan.isEmpty ? null : _plan(plan),
      output: subagentId == null
          ? null
          : HermesSubagentOutputDto(
              subagentId: subagentId,
              loaded: output?.tail != null || (output?.failed ?? false),
              failed: output?.failed ?? false,
              available: output?.tail?.available ?? false,
              text: output?.tail?.text ?? '',
              truncated: output?.tail?.truncated ?? false,
            ),
      workingDirectory: directory,
      sideTasks: <HermesSideTaskDto>[
        for (final task in sideTasks) _sideTask(task),
      ],
      queueListed: queue != null,
      queue: <HermesQueuedTurnDto>[
        for (final turn in queue ?? const <core.HermesQueuedTurn>[])
          HermesQueuedTurnDto(
            id: turn.id,
            text: turn.text,
            editable: turn.editable,
          ),
      ],
      connection: queue != null ? _connection.current : null,
    );
  }

  // ---------------------------------------------------------------------------
  // hermes.work.editQueued, hermes.work.removeQueued
  // ---------------------------------------------------------------------------

  /// New words for a queued turn of [HermesQueuedTurnEdit.chatId].
  Future<HermesQueueResult> editQueued(HermesQueuedTurnEdit request) async {
    final text = request.text.trim();
    if (text.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a queued turn needs words',
      );
    }
    final result = await _onConnection(
      request.connection,
      (service, sessionId) => _unknownUnreached(
        () => service.editQueuedTurn(
          sessionId,
          request.turnId,
          text,
          submissionId: request.editId,
        ),
        (
          outcome: core.HermesQueueOutcome.unknown,
          submissionId: request.editId ?? const Uuid().v4(),
        ),
      ),
      request.chatId,
    );
    return HermesQueueResult(
      outcome: _outcome(result.outcome),
      editId: result.submissionId,
    );
  }

  /// Takes a queued turn of [HermesQueuedTurnRef.chatId] out.
  Future<HermesQueueResult> removeQueued(HermesQueuedTurnRef request) async {
    final outcome = await _onConnection(
      request.connection,
      (service, sessionId) => _unknownUnreached(
        () => service.removeQueuedTurn(sessionId, request.turnId),
        core.HermesQueueOutcome.unknown,
      ),
      request.chatId,
    );
    return HermesQueueResult(outcome: _outcome(outcome));
  }

  /// What [change] answers, and [unknown] where Hermes is out of reach.
  static Future<T> _unknownUnreached<T>(
    Future<T> Function() change,
    T unknown,
  ) async {
    try {
      return await change();
    } on Object catch (error) {
      if (!hermesOutOfReach(error)) rethrow;
      return unknown;
    }
  }

  /// Runs [body] on the connection [asked] names (the one in use when it
  /// names none), and refuses what it answered once another connection is
  /// in use: that answer was another gateway's.
  Future<T> _onConnection<T>(
    String? asked,
    Future<T> Function(HermesDesktopApiService service, String sessionId) body,
    String chatId,
  ) async {
    _connection.require(asked);
    final began = _connection.current;
    final sessionId = _sessionOf(chatId);
    final service = _desktop();
    try {
      final result = await _guard(() => body(service, sessionId));
      _connection.stillCurrent(began);
      return result;
    } on RpcError {
      _connection.stillCurrent(began);
      rethrow;
    }
  }

  static HermesQueueOutcome _outcome(core.HermesQueueOutcome outcome) =>
      switch (outcome) {
        core.HermesQueueOutcome.done => HermesQueueOutcome.done,
        core.HermesQueueOutcome.started => HermesQueueOutcome.started,
        core.HermesQueueOutcome.gone => HermesQueueOutcome.gone,
        core.HermesQueueOutcome.unsupported => HermesQueueOutcome.unsupported,
        core.HermesQueueOutcome.unknown => HermesQueueOutcome.unknown,
      };

  static HermesSideTaskDto _sideTask(core.HermesSideTask task) =>
      HermesSideTaskDto(
        id: task.id,
        kind: task.kind.name,
        prompt: task.prompt,
        running: task.running,
        text: task.text,
        failed: task.failed,
      );

  // ---------------------------------------------------------------------------
  // hermes.work.ask, hermes.work.dismiss
  // ---------------------------------------------------------------------------

  HermesDesktopApiService _desktop() {
    final service = _container.read(hermesApiServiceProvider);
    if (service is HermesDesktopApiService) return service;
    throw const RpcError(
      code: ConduitErrorCodes.unsupported,
      debugMessage: 'only a Hermes Desktop Gateway takes this',
    );
  }

  /// A side question or background run from [HermesSideTaskStart.chatId];
  /// its answer comes with the chat's work.
  Future<HermesSideTaskDto> ask(HermesSideTaskStart request) async {
    final sessionId = _sessionOf(request.chatId);
    final kind = core.HermesSideTaskKind.values
        .where((kind) => kind.name == request.kind)
        .firstOrNull;
    final text = request.text.trim();
    if (kind == null || text.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'a side task needs a kind and words',
      );
    }
    final service = _desktop();
    return _sideTask(
      await _sendWords(
        request.chatId,
        request.typed ?? '/${kind.name} $text',
        () => service.askAside(sessionId, kind, text),
      ),
    );
  }

  /// Keeps the words of a command until Hermes took them (`DraftsService.keepWords`).
  Future<KeptWords?> Function(String chatId, String words)? keepsWords;

  /// [_guard] for a command with [words] of the user's, as they were typed.
  Future<T> _sendWords<T>(
    String chatId,
    String words,
    Future<T> Function() send, {
    bool Function(T result)? took,
  }) => sendHermesWords(
    HermesConnectionThen(_container, _connection),
    keepsWords?.call(chatId, words),
    () => _guard(send),
    took: took ?? (_) => true,
  );

  OkResult dismiss(HermesSideTaskRef request) {
    final sessionId = _sessionOf(request.chatId);
    return OkResult(ok: _desktop().dismissSideTask(sessionId, request.taskId));
  }

  // ---------------------------------------------------------------------------
  // hermes.completeSlash, hermes.completePath
  // ---------------------------------------------------------------------------

  /// The gateway's completions for a `/` command's words, in the chat's
  /// session when [HermesCompleteRequest.chatId] is a Hermes chat.
  Future<HermesCompletions> completeSlash(HermesCompleteRequest request) =>
      _completions(
        request,
        (service, storedId) =>
            service.completeSlash(request.text, storedId: storedId),
      );

  /// The gateway's completions for an `@` word.
  Future<HermesCompletions> completePath(HermesCompleteRequest request) =>
      _completions(
        request,
        (service, storedId) =>
            service.completePath(request.text, storedId: storedId),
      );

  Future<HermesCompletions> _completions(
    HermesCompleteRequest request,
    Future<core.HermesCompletions> Function(
      HermesDesktopApiService service,
      String? storedId,
    )
    complete,
  ) async {
    final service = _desktop();
    final chatId = request.chatId;
    final storedId = chatId == null ? null : hermesSessionOf(chatId);
    // What is being typed there is not another connection's to read.
    if (storedId != null && _connection.isElsewhere(storedId)) {
      return const HermesCompletions();
    }
    final result = await _guard(() => complete(service, storedId));
    return HermesCompletions(
      items: <HermesCompletionDto>[
        for (final item in result.items)
          HermesCompletionDto(
            text: item.text,
            display: item.display,
            meta: item.meta,
          ),
      ],
      replaceFrom: result.replaceFrom,
    );
  }

  static HermesPlanDto _plan(HermesTodoState plan) => HermesPlanDto(
    items: <HermesPlanItemDto>[
      for (final item in plan.items)
        HermesPlanItemDto(
          id: item.id,
          content: item.content,
          status: switch (item.status) {
            HermesTodoStatus.pending => 'pending',
            HermesTodoStatus.inProgress => 'in_progress',
            HermesTodoStatus.completed => 'completed',
            HermesTodoStatus.cancelled => 'cancelled',
          },
          depth: plan.depthOf(item),
        ),
    ],
    done: plan.done,
    active: plan.active,
    currentId: plan.current?.id,
    revision: plan.revision,
  );

  HermesBackgroundWorkController _controller(String chatId) {
    _sessionOf(chatId);
    final watch = _watches[chatId];
    if (watch == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'that chat is not watched (hermes.work.watch)',
      );
    }
    return watch.container.read(hermesBackgroundWorkProvider.notifier);
  }

  Future<OkResult> steer(HermesSteerSubagent request) async {
    final text = request.text.trim();
    if (text.isEmpty) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'nothing to send',
      );
    }
    final ok = await _guard(
      () => _controller(request.chatId).steer(request.subagentId, text),
    );
    return OkResult(ok: ok);
  }

  Future<OkResult> stop(HermesSubagentRef request) async {
    final found = await _guard(
      () => _controller(request.chatId).stop(request.subagentId),
    );
    return OkResult(ok: found);
  }

  Future<HermesProcessKill> kill(HermesProcessRef request) async {
    final result = await _guard(
      () => _controller(request.chatId).kill(request.processId),
    );
    return HermesProcessKill(
      status: switch (result.status) {
        core.HermesProcessKillStatus.killed => HermesProcessKillStatus.killed,
        core.HermesProcessKillStatus.alreadyExited =>
          HermesProcessKillStatus.alreadyExited,
        core.HermesProcessKillStatus.notFound =>
          HermesProcessKillStatus.notFound,
        core.HermesProcessKillStatus.failed => HermesProcessKillStatus.failed,
      },
      output: result.output,
      error: result.error,
    );
  }

  // ---------------------------------------------------------------------------
  // hermes.context.*
  // ---------------------------------------------------------------------------

  /// The Hermes session behind [chatId]: a Hermes chat's own. Refused for one
  /// of another connection than the one in use.
  String _sessionOf(String chatId) {
    final sessionId = hermesSessionOf(chatId);
    if (sessionId == null) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'not a Hermes chat',
      );
    }
    _connection.requireSession(sessionId);
    return sessionId;
  }

  Future<HermesContextReportDto> context(HermesContextRef request) async {
    final sessionId = _sessionOf(request.chatId);
    final service = _container.read(hermesApiServiceProvider);
    if (service == null) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'Hermes is not connected',
      );
    }
    final report = await _guard(
      () => loadHermesContextReport(service, sessionId),
    );
    return _report(
      report,
      compacting:
          service is HermesDesktopApiService &&
          service.compactionPending(sessionId),
    );
  }

  Future<HermesCompactResultDto> compact(HermesCompact request) async {
    final sessionId = _sessionOf(request.chatId);
    final service = _container.read(hermesApiServiceProvider);
    if (service is! HermesDesktopApiService) {
      throw const RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: 'only a Hermes Desktop Gateway compacts a chat',
      );
    }
    final focus = request.focus?.trim();
    Future<core.HermesCompactResult> compacts() => service.compactSession(
      sessionId,
      focus: focus == null || focus.isEmpty ? null : focus,
    );
    final typed = request.typed;
    final result = typed == null
        ? await _guard(compacts)
        : await _sendWords(
            request.chatId,
            typed,
            compacts,
            took: (result) => switch (result.outcome) {
              core.HermesCompactOutcome.aborted ||
              core.HermesCompactOutcome.busy => false,
              _ => true,
            },
          );
    return HermesCompactResultDto(
      outcome: switch (result.outcome) {
        core.HermesCompactOutcome.compacted => HermesCompactOutcome.compacted,
        core.HermesCompactOutcome.unchanged => HermesCompactOutcome.unchanged,
        core.HermesCompactOutcome.refused => HermesCompactOutcome.refused,
        core.HermesCompactOutcome.aborted => HermesCompactOutcome.aborted,
        core.HermesCompactOutcome.pending => HermesCompactOutcome.pending,
        core.HermesCompactOutcome.busy => HermesCompactOutcome.busy,
      },
      beforeTokens: result.beforeTokens,
      afterTokens: result.afterTokens,
      beforeMessages: result.beforeMessages,
      afterMessages: result.afterMessages,
    );
  }

  static HermesContextReportDto _report(
    core.HermesContextReport report, {
    required bool compacting,
  }) {
    final totals = report.totals;
    HermesPlanGaugeDto gauge(core.HermesPlanGauge gauge) => HermesPlanGaugeDto(
      id: gauge.id,
      title: gauge.title,
      usedFraction: gauge.usedFraction,
      resetsAtMs: gauge.resetsAt?.millisecondsSinceEpoch,
    );
    HermesUsageBarDto? bar(core.HermesUsageBar? bar) => bar == null
        ? null
        : HermesUsageBarDto(
            kind: bar.kind,
            fill: bar.fill,
            remaining: bar.remaining,
            total: bar.total,
            spent: bar.spent,
            usedPercent: bar.usedPercent,
          );
    final bars = report.usageBars;
    final plan = report.providerPlan;
    return HermesContextReportDto(
      model: report.model,
      contextUsed: report.contextUsed,
      contextMax: report.contextMax,
      contextEstimated: report.contextEstimated,
      estimatedTotal: report.estimatedTotal,
      categories: <HermesContextCategoryDto>[
        for (final category in report.categories)
          HermesContextCategoryDto(
            id: category.id,
            label: category.label,
            tokens: category.tokens,
          ),
      ],
      totals: HermesTokenTotalsDto(
        input: totals.input,
        output: totals.output,
        reasoning: totals.reasoning,
        cacheRead: totals.cacheRead,
        cacheWrite: totals.cacheWrite,
        cacheHitPercent: totals.cacheHitPercent,
        total: totals.total,
        calls: totals.calls,
        compressions: totals.compressions,
        costUsd: totals.costUsd,
        costEstimated: totals.costEstimated,
      ),
      planGauges: report.planGauges.map(gauge).toList(growable: false),
      creditsLines: report.creditsLines,
      usageBars: bars == null
          ? null
          : HermesUsageBarsDto(
              planName: bars.planName,
              renews: bars.renews,
              plan: bar(bars.plan),
              topup: bar(bars.topup),
              totalSpendable: bars.totalSpendable,
            ),
      providerPlan: plan == null || plan.isEmpty
          ? null
          : HermesProviderPlanDto(
              provider: plan.provider,
              planName: plan.planName,
              gauges: plan.gauges.map(gauge).toList(growable: false),
              rateLimited: plan.rateLimited,
              rateLimitedUntilMs: plan.rateLimitedUntil?.millisecondsSinceEpoch,
              usageLevel: plan.usageLevel,
              usageMultiplier: plan.usageMultiplier,
              usageBasis: plan.usageBasis,
            ),
      canCompact: report.canCompact,
      compacting: compacting,
    );
  }

  // ---------------------------------------------------------------------------
  // hermes.decisions.*
  // ---------------------------------------------------------------------------

  /// Offered questions, by their `ui.request` id.
  final Map<String, _Offer> _offers = <String, _Offer>{};

  /// The `ui.request` id of each question offered, by the question.
  final Map<String, String> _offered = <String, String>{};

  static String _key(String chatId, HermesPendingDecision decision) =>
      '$chatId\u0000${decision.runtimeId}\u0000${decision.requestId}';

  /// [message], an answer in [chatId]'s live scope [container], changed:
  /// offers the question it waits on, once, and settles a card whose
  /// question went away (answered elsewhere, or expired).
  void project(
    String chatId,
    ProviderContainer container,
    String ownerConversationId,
    ChatMessage message,
  ) {
    final decision = answerableHermesDecisionOf(container, message);
    for (final offer in _offers.values.toList()) {
      if (offer.chatId != chatId || offer.decision.messageId != message.id) {
        continue;
      }
      final renewed =
          decision != null &&
          (decision.requestId != offer.decision.requestId ||
              decision.runtimeId != offer.decision.runtimeId);
      // The same question asked again under new ids (a resumed session
      // replays what it still waits on), by the connection that asked: its
      // card stays, with what the user is typing into it, and its answer
      // goes to the question as asked now. Asked by another connection, it
      // is another card: nothing typed for one goes to the next.
      if (renewed &&
          hermesDecisionsAskTheSame(offer.decision, decision) &&
          identical(
            offer.container.read(hermesApiServiceProvider),
            offer.service,
          )) {
        _renew(offer, chatId, decision);
        continue;
      }
      if (decision == null || renewed) {
        _settle(offer, choice: 'deny');
      } else {
        // The same request shown again, as it stands now: a reconnect replay
        // brings the answers another surface locked, which [answer] leaves
        // out. Its deadline and turn stay.
        offer.decision = decision;
        _refreshQuestions(offer);
      }
    }
    if (decision == null) return;
    final key = _key(chatId, decision);
    if (_offered.containsKey(key)) return;
    _offer(chatId, container, ownerConversationId, decision, key);
  }

  /// Asks the windows [decision], waiting in [chatId], the chat the phone
  /// app has open over the root [container], until [until] completes: no
  /// default answers it, and its answer goes only while [holds] does (the
  /// app still shows that chat to the account that was asked). Completes
  /// once its request ends: true when Hermes took an answer or had already
  /// settled the question, or nothing was asked; false when it ended
  /// otherwise (a window dismissed it, Hermes's connection changed), so the
  /// caller may ask it again.
  Future<bool> askAppChat(
    String chatId,
    ProviderContainer container,
    String ownerConversationId,
    HermesPendingDecision decision, {
    required Future<void> until,
    required bool Function() holds,
  }) async {
    if (_disposed) return true;
    final offer = _offer(
      chatId,
      container,
      ownerConversationId,
      decision,
      _key(chatId, decision),
      appChat: (until: until, holds: holds),
    );
    if (offer == null) return true;
    await offer.ended.future;
    return offer.took || _disposed;
  }

  /// [decision], the question the app's chat waits on now, for the request
  /// [askAppChat] put until [until]: the same question asked again under
  /// new ids by the connection that asked keeps its card, as [project]
  /// keeps a window's. False when it is another question, whose request
  /// the caller takes back and puts anew.
  bool followAppChat(Future<void> until, HermesPendingDecision decision) {
    final offer = _offers.values
        .where((offer) => identical(offer.until, until))
        .firstOrNull;
    if (offer == null) return true;
    if (offer.decision.requestId == decision.requestId &&
        offer.decision.runtimeId == decision.runtimeId) {
      // As it stands now: what another surface locked meanwhile is left out
      // of the answer ([answer]). Its deadline and turn stay.
      offer.decision = decision;
      _refreshQuestions(offer);
      return true;
    }
    if (hermesDecisionsAskTheSame(offer.decision, decision) &&
        identical(
          offer.container.read(hermesApiServiceProvider),
          offer.service,
        )) {
      _renew(offer, offer.chatId, decision);
      return true;
    }
    return false;
  }

  _Offer? _offer(
    String chatId,
    ProviderContainer container,
    String ownerConversationId,
    HermesPendingDecision decision,
    String key, {
    ({Future<void> until, bool Function() holds})? appChat,
  }) {
    final ask = _uiRequests;
    if (ask == null) return null;
    final timeout = decision.expiresAt.difference(DateTime.now().toUtc());
    if (timeout <= Duration.zero) return null;
    final prompt = decision.prompt?.trim() ?? '';
    final (kind, code, args) = switch (decision.kind) {
      HermesDecisionKind.sudo => (
        UiRequestKind.hermesSudo,
        'hermes.sudo',
        <String, String>{'prompt': prompt},
      ),
      HermesDecisionKind.secret => (
        UiRequestKind.hermesSecret,
        'hermes.secret',
        <String, String>{'prompt': prompt},
      ),
      HermesDecisionKind.mcpSetup => (
        UiRequestKind.hermesDecision,
        'hermes.mcpSetup',
        <String, String>{
          'server': decision.mcpServer?.trim() ?? '',
          'action': decision.mcpAction?.trim() ?? '',
        },
      ),
      HermesDecisionKind.clarification => (
        UiRequestKind.hermesClarify,
        'hermes.clarify',
        <String, String>{'prompt': prompt},
      ),
    };
    final detail = _detail(chatId, decision);
    final opened = ask.open(
      kind,
      messageCode: code,
      args: args,
      detail: detail,
      timeout: timeout,
      // Nothing is answered in a person's place.
      defaultChoice: appChat == null ? 'deny' : 'none',
      until: appChat?.until,
      held: appChat != null,
    );
    final offer = _Offer(
      chatId: chatId,
      requestId: opened.requestId,
      key: key,
      decision: decision,
      container: container,
      owner: ownerConversationId,
      service: container.read(hermesApiServiceProvider),
      until: appChat?.until,
      holds: appChat?.holds,
    );
    _offers[offer.requestId] = offer;
    _offered[key] = offer.requestId;
    // Held while it waits: the answer goes through the chat's scope, even
    // once its turn has ended. The app's chat is the root's, which no
    // window holds.
    if (appChat == null) {
      unawaited(
        _hold(chatId).then((_) {
          if (offer.done) {
            _release(chatId);
          } else {
            offer.held = true;
          }
        }, onError: (Object _) {}),
      );
    }
    unawaited(
      opened.answer.then((_) => _forget(offer), onError: (Object _) {}),
    );
    return offer;
  }

  static Map<String, dynamic> _detail(
    String chatId,
    HermesPendingDecision decision,
  ) => <String, dynamic>{
    'chatId': chatId,
    if (decision.kind == HermesDecisionKind.clarification)
      'questions': _questions(decision),
  };

  /// The questions a `hermesClarify` card asks: a form's, or the one a
  /// plain reply asks (its prompt, with its choices).
  static List<Map<String, dynamic>> _questions(HermesPendingDecision decision) {
    final questions = decision.questions.isNotEmpty
        ? decision.questions
        : <HermesClarifyQuestion>[
            HermesClarifyQuestion(
              id: kHermesSingleClarifyQuestionId,
              text: decision.prompt?.trim() ?? '',
              choices: decision.choices,
              multiSelect: decision.multiSelect,
            ),
          ];
    return <Map<String, dynamic>>[
      for (final question in questions)
        <String, dynamic>{
          'id': question.id,
          'text': question.text,
          'choices': <Map<String, dynamic>>[
            for (final choice in question.choices)
              <String, dynamic>{
                // What goes back: the whole choice, as Hermes sent it (its
                // "(Recommended)" label is taken off by the answer).
                'value': hermesClarifyBareChoice(choice),
                'label': hermesClarifyChoiceLabel(choice),
                'recommended': hermesClarifyChoiceIsRecommended(choice),
              },
          ],
          'multiSelect': question.multiSelect,
          'locked': question.locked,
          'lockedAnswer': ?question.lockedAnswer,
        },
    ];
  }

  /// Answers the question behind the card [request] names, and waits for
  /// Hermes to take it.
  Future<HermesDecisionResult> answer(HermesDecisionAnswer request) async {
    final offer = _offers[request.requestId];
    // Gone: answered on another device, or it expired.
    if (offer == null || offer.done) {
      return const HermesDecisionResult(status: HermesDecisionStatus.settled);
    }
    if (offer.answering) {
      return const HermesDecisionResult(status: HermesDecisionStatus.failed);
    }
    // Asked by another connection than the one now set: a password or
    // secret typed for it never goes to this one. The question ended with
    // its connection.
    if (!identical(
      offer.container.read(hermesApiServiceProvider),
      offer.service,
    )) {
      _settle(offer, choice: 'deny');
      return const HermesDecisionResult(status: HermesDecisionStatus.settled);
    }
    final before = offer.unconfirmed;
    final again =
        before != null && request.answers.isEmpty && request.value == null;
    // No other answer goes after one that may have arrived.
    if (before != null && !again) {
      return const HermesDecisionResult(status: HermesDecisionStatus.failed);
    }
    offer.answering = true;
    final decision = offer.decision;
    // The question as asked now: a replay meanwhile ([_renew]) makes this
    // answer one to the question as it was, which settles nothing.
    final turn = offer.turn;
    bool current() =>
        !offer.done && offer.turn == turn && (offer.holds?.call() ?? true);
    // A question another surface locked keeps its lock, as the core's own
    // answers leave it out (`hermesClarifyAnswers`): Hermes lays a form's
    // answers over its locks, so one sent for it would replace it. A window
    // may not know of the lock yet: a replay keeps its card as it was asked.
    final locked = {
      for (final question in decision.questions)
        if (question.locked) question.id,
    };
    final answers = again
        ? before.answers
        : <String, String?>{
      for (final answer in request.answers)
        if (!locked.contains(answer.questionId))
          answer.questionId: answer.answer,
    };
    // A plain reply (asked without question text) takes its one answer as
    // a value.
    final value = again
        ? before.value
        : decision.isForm
        ? null
        : request.value ?? answers[kHermesSingleClarifyQuestionId];
    HermesDecisionAnswerOutcome outcome;
    try {
      // The core tells a failed answer in its outcome: one refused for a
      // gateway set to Always fails here instead, for the card to say why.
      outcome = await refusingAlways(
        () => answerHermesDecision(
          offer.container,
          decision,
          ownerConversationId: offer.owner,
          value: value,
          answers: decision.isForm ? answers : null,
          isCurrent: current,
        ),
      );
    } on TailscaleRouteRefused {
      rethrow;
    } on Object catch (error) {
      DebugLogger.warning(
        'hermes-decision-answer-failed',
        scope: 'daemon/hermes',
        data: <String, Object?>{'kind': decision.kind.name},
      );
      outcome = HermesDecisionAnswerOutcome.failed;
      assert(error is! Error, '$error');
    } finally {
      offer.answering = false;
    }
    if (!current()) {
      // Hermes tells every window that a question is settled before it replies to
      // the answer that settled it: the card can go by our own. Not one that is
      // asked again by now, which that answer does not settle.
      return HermesDecisionResult(
        status:
            outcome == HermesDecisionAnswerOutcome.answered &&
                offer.turn == turn
            ? HermesDecisionStatus.answered
            : offer.done
            ? HermesDecisionStatus.settled
            : HermesDecisionStatus.failed,
      );
    }
    final failed = outcome == HermesDecisionAnswerOutcome.failed;
    offer.unconfirmed = outcome == HermesDecisionAnswerOutcome.unsure
        ? (answers: answers, value: value)
        // That sending it again failed says nothing of the first.
        : failed
        ? before
        : null;
    if (before != null || offer.unconfirmed != null) {
      _refresh(offer, failed: failed);
    }
    switch (outcome) {
      case HermesDecisionAnswerOutcome.answered:
        offer.took = true;
        _settle(offer, choice: 'allow');
        return const HermesDecisionResult(
          status: HermesDecisionStatus.answered,
        );
      case HermesDecisionAnswerOutcome.settled:
        offer.took = true;
        _settle(offer, choice: 'deny');
        return const HermesDecisionResult(status: HermesDecisionStatus.settled);
      case HermesDecisionAnswerOutcome.failed ||
          HermesDecisionAnswerOutcome.unsure:
        return const HermesDecisionResult(status: HermesDecisionStatus.failed);
    }
  }

  /// Points [offer]'s card at [decision], the question it shows asked
  /// again under new ids.
  void _renew(_Offer offer, String chatId, HermesPendingDecision decision) {
    // Said in the log as a warning (the daemon's log keeps no core info):
    // a replay that would have reset a card the user may be typing into.
    DebugLogger.warning(
      'hermes-decision-replayed',
      scope: 'daemon/hermes',
      data: <String, Object?>{'kind': decision.kind.name},
    );
    if (_offered[offer.key] == offer.requestId) _offered.remove(offer.key);
    // Asked again with more time: its card waits until then, under the same
    // request, and never less than it had.
    if (decision.expiresAt.isAfter(offer.decision.expiresAt)) {
      _uiRequests?.extend(
        offer.requestId,
        decision.expiresAt.difference(DateTime.now().toUtc()),
      );
    }
    offer.key = _key(chatId, decision);
    offer.decision = decision;
    offer.turn++;
    _offered[offer.key] = offer.requestId;
    // Hermes waits still: the answer didn't arrive.
    final before = offer.unconfirmed;
    offer.unconfirmed = null;
    before == null ? _refreshQuestions(offer) : _refresh(offer);
  }

  /// Puts [offer]'s form again, as the same request, when its questions
  /// changed: one locked on another surface is shown read only.
  void _refreshQuestions(_Offer offer) {
    if (offer.decision.kind == HermesDecisionKind.clarification) _refresh(offer);
  }

  /// [failed]: sending the unconfirmed answer again did.
  void _refresh(_Offer offer, {bool failed = false}) {
    final unconfirmed = offer.unconfirmed;
    _uiRequests?.refresh(offer.requestId, {
      ..._detail(offer.chatId, offer.decision),
      if (unconfirmed != null)
        ...lastAnswerDetail((
          failed: failed,
          unsure: true,
          again: true,
          given: offer.decision.sensitive
              ? null
              : offer.decision.isForm
              ? unconfirmed.answers.values.nonNulls.join('\n')
              : unconfirmed.value,
        )),
    });
  }

  void _settle(_Offer offer, {required String choice}) {
    if (offer.done) return;
    _uiRequests?.settle(offer.requestId, choice: choice);
    _forget(offer);
  }

  void _forget(_Offer offer) {
    if (offer.done) return;
    offer.done = true;
    offer.unconfirmed = null;
    offer.ended.complete();
    _offers.remove(offer.requestId);
    if (_offered[offer.key] == offer.requestId) _offered.remove(offer.key);
    if (offer.held) {
      offer.held = false;
      _release(offer.chatId);
    }
  }

  bool _disposed = false;

  /// Everything a closing daemon still holds.
  void dispose() {
    _disposed = true;
    for (final offer in _offers.values.toList()) {
      _forget(offer);
    }
    for (final watch in _watches.values.toList()) {
      _close(watch);
    }
  }

  static Future<T> _guard<T>(Future<T> Function() body) async {
    try {
      return await body();
    } on RpcError {
      rethrow;
    } on Object catch (error) {
      throw RpcError(
        code: ConduitErrorCodes.serverError,
        debugMessage: _short('$error'),
      );
    }
  }

  static String _short(String text) =>
      text.length <= 200 ? text : '${takeUtf16Prefix(text, 199)}…';
}

final class _Watch {
  _Watch(this.chatId, this.container, {required this.held});

  final String chatId;
  final ProviderContainer container;

  /// [container] is the chat's scope, held until the watch closes; false
  /// for the app's open chat, read over the root.
  final bool held;

  /// The windows watching, each with the subagent whose output it reads.
  final Map<String, String?> windows = <String, String?>{};
  final List<ProviderSubscription<Object?>> subscriptions =
      <ProviderSubscription<Object?>>[];

  /// The subagent whose output is read, and its subscription.
  String? outputFor;
  ProviderSubscription<HermesSubagentTailView>? output;

  /// The connection's side task changes, while it is a Desktop Gateway.
  StreamSubscription<String>? sideTasks;

  /// The connection's queue changes, while it is a Desktop Gateway.
  StreamSubscription<String>? queueChanges;

  /// The connection whose queue read is out, and the one whose last read
  /// listed nothing (an older gateway, or a failed read): not read again
  /// until the queue or the connection changes.
  Object? queueReading;
  Object? queueSettled;

  /// Bumped by every queue change heard: a read that began before one
  /// cannot settle the watch.
  int queueGeneration = 0;
  HermesWork? last;
  bool scheduled = false;
  bool closed = false;
}

final class _Offer {
  _Offer({
    required this.chatId,
    required this.requestId,
    required this.key,
    required this.decision,
    required this.container,
    required this.owner,
    required this.service,
    this.until,
    this.holds,
  });

  final String chatId;
  final String requestId;

  /// The question it shows, as asked now ([HermesCardsService._renew]
  /// moves it to a replay's ids).
  String key;
  HermesPendingDecision decision;
  final ProviderContainer container;

  /// The conversation that asked, as the scope opened it.
  final String owner;

  /// The Hermes connection that asked: only it is answered, and only its
  /// replays renew the card.
  final HermesBackendService? service;

  /// The app's open chat's question ([HermesCardsService.askAppChat]):
  /// what takes it back, and whether the app still shows it to the account
  /// that was asked. Null for a window's chat.
  final Future<void>? until;
  final bool Function()? holds;

  /// The answer of which nothing is known, to send once more: a password or a
  /// secret too, so it goes with the card, and no window is told of it.
  ({Map<String, String?> answers, String? value})? unconfirmed;

  /// Hermes took an answer, or had already settled the question.
  bool took = false;
  final Completer<void> ended = Completer<void>();

  /// Bumped by each replay ([HermesCardsService._renew]): an answer sent
  /// under an older one settles nothing.
  int turn = 0;
  bool answering = false;
  bool held = false;
  bool done = false;
}
