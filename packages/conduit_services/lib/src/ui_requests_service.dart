import 'dart:async';

import 'package:collection/collection.dart';
import 'package:conduit_core/features/librechat/services/librechat_pause_controller.dart';
import 'package:conduit_core/ports/ui_request_port.dart';
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:uuid/uuid.dart';

import 'event_bus.dart';

/// What became of the last answer to a question that is put again: it did not arrive
/// (`failed`), or nothing says whether one did (`unsure`: `given`, with whether the
/// same one may go [UiRequestDetail.again]). With both, sending it again failed.
typedef LastAnswer = ({bool failed, bool unsure, bool again, String? given});

const LastAnswer kAnswerFailed = (
  failed: true,
  unsure: false,
  again: false,
  given: null,
);

Map<String, dynamic> lastAnswerDetail(LastAnswer? last) => <String, dynamic>{
  if (last != null && last.failed) UiRequestDetail.failed: true,
  if (last != null && last.unsure) ...{
    UiRequestDetail.unconfirmed: last.again
        ? UiRequestDetail.again
        : UiRequestDetail.wait,
    UiRequestDetail.given: ?last.given,
  },
};

/// The core asking a person something, answered from any window.
///
/// Implements the core's [UiRequestPort], so the streaming pipeline asks
/// the same way it does on mobile. The question goes out as a `ui.request`
/// event and the answer comes back through `ui.respond`.
///
/// One broker for the whole daemon, not one per window. A tool that wants
/// approval belongs to a turn, and a turn belongs to no particular window.
/// The request goes to every window, and the first answer counts. The
/// earlier per-session version waited on an answer from exactly one
/// window, which nothing ever called.
///
/// The conservative answer is the default everywhere a person does not
/// answer: no window open, the last window closed, a timeout. A tool never
/// runs, and a prompt never gets a value, by omission. Two are never answered
/// so, and only go: what the app's own open chat asks
/// ([askAppHermesApproval], [askAppMcpApproval], a Hermes question [open]ed
/// held), which the app shows on its own card too; and any Hermes approval
/// ([askHermesApproval]), which waits at Hermes, also for another device, after
/// the app has quit.
final class UiRequestsService implements UiRequestPort {
  UiRequestsService(this._events, {Duration? promptTimeout})
    : _promptTimeout = promptTimeout ?? promptLimit {
    _events.tap(_followRemaps);
  }

  final EventBus _events;

  static const Duration promptLimit = Duration(minutes: 5);

  /// How long a free-text prompt waits. Confirmations wait indefinitely: a
  /// tool approval left unanswered should stay unanswered, not quietly
  /// turn into a decision.
  final Duration _promptTimeout;

  static const Uuid _uuid = Uuid();

  final Map<String, ({UiRequest request, Completer<UiResponse> answer})>
  _pending = <String, ({UiRequest request, Completer<UiResponse> answer})>{};

  /// LibreChat's cards whose answer is on its way ([answerIsOver]).
  final Map<String, UiRequest> _sending = <String, UiRequest>{};

  /// Chats' new ids by their old ones (`route.remap`).
  final Map<String, String> _moved = <String, String>{};

  /// A chat's id moved: the requests that name it do so by its new one from
  /// now on, also for a window that connects later ([pending]).
  void _followRemaps(String event, String? _, Map<String, dynamic> payload) {
    if (event != ConduitEvents.routeRemap) return;
    final remap = RouteRemap.fromJson(payload);
    if (remap.fromId == remap.toId) return;
    // An id a chat has again leads nowhere.
    _moved
      ..remove(remap.toId)
      ..[remap.fromId] = remap.toId;
    _pending.updateAll(
      (_, entry) => (request: _named(entry.request), answer: entry.answer),
    );
    _sending.updateAll((_, request) => _named(request));
  }

  /// [request] with its chat's id of today.
  UiRequest _named(UiRequest request) {
    String? now(Object? id) {
      String? current;
      for (var next = _moved[id]; next != null; next = _moved[next]) {
        current = next;
      }
      return current;
    }

    final detail = now(request.detail['chatId']);
    final arg = now(request.messageArgs['chatId']);
    if (detail == null && arg == null) return request;
    return request.copyWith(
      detail: {...request.detail, 'chatId': ?detail},
      messageArgs: {...request.messageArgs, 'chatId': ?arg},
    );
  }

  /// Requests a window answered (not settled with their default), until
  /// the one who asked reads the answer.
  final Set<String> _answeredByWindow = <String>{};

  /// Requests no default settles: those the app's own open chat asked, and
  /// Hermes approvals.
  final Set<String> _held = <String>{};

  /// When each request with a timeout takes its default ([extend] moves it).
  final Map<String, Timer> _deadlines = <String, Timer>{};

  /// Requests still waiting, for a window that connects after they were
  /// sent.
  List<UiRequest> get pending =>
      _pending.values.map((entry) => entry.request).toList(growable: false);

  /// Records an answer. False when nothing is waiting for it: it came late,
  /// or another window answered first.
  bool respond(UiResponse response) {
    final entry = _pending.remove(response.requestId);
    _held.remove(response.requestId);
    _deadlines.remove(response.requestId)?.cancel();
    if (entry == null || entry.answer.isCompleted) return false;
    _answeredByWindow.add(response.requestId);
    entry.answer.complete(response);
    if (_isSent(entry.request)) {
      _sending[response.requestId] = entry.request;
    } else {
      _publishSettled(response.requestId);
    }
    return true;
  }

  /// Whether the answer to [request] goes to LibreChat now: to its only card, or to
  /// the last of several, which are sent together. The card stays until that is over.
  static bool _isSent(UiRequest request) {
    if (request.kind != UiRequestKind.libreChatToolCall &&
        request.kind != UiRequestKind.libreChatQuestion) {
      return false;
    }
    final progress = request.messageArgs['progress']?.split('/');
    return progress == null || progress.first == progress.last;
  }

  /// Takes LibreChat's card [requestId] away, if it stayed while its answer was on its
  /// way: that was taken, or the card is put again.
  void answerIsOver(String requestId) {
    if (_sending.remove(requestId) != null) _publishSettled(requestId);
  }

  /// Settles everything with its default once no window is left to ask.
  void onWindowsChanged() {
    if (_events.subscriberCount > 0) return;
    for (final id in _pending.keys.toList()) {
      if (_held.contains(id)) continue;
      final entry = _pending.remove(id)!;
      _deadlines.remove(id)?.cancel();
      entry.answer.complete(
        UiResponse(requestId: id, choice: entry.request.defaultChoice),
      );
    }
  }

  @override
  Future<bool> confirm({
    required String title,
    String message = '',
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
  }) async {
    final response = await _ask(
      UiRequestKind.confirm,
      args: <String, String>{
        'title': title,
        'message': message,
        'confirmLabel': ?confirmLabel,
        'cancelLabel': ?cancelLabel,
      },
      detail: <String, dynamic>{'chatId': ?chatId},
    );
    return response.choice == 'allow';
  }

  @override
  Future<String?> promptForText({
    required String title,
    String message = '',
    String? placeholder,
    String? initialValue,
    UiTextInputType inputType = UiTextInputType.text,
    List<UiSelectOption> options = const <UiSelectOption>[],
    String? confirmLabel,
    String? cancelLabel,
    String? chatId,
    Future<void>? until,
  }) async {
    final response = await _ask(
      UiRequestKind.inputPrompt,
      args: <String, String>{
        'title': title,
        'message': message,
        'placeholder': ?placeholder,
        'initialValue': ?initialValue,
        'confirmLabel': ?confirmLabel,
        'cancelLabel': ?cancelLabel,
      },
      detail: <String, dynamic>{'chatId': ?chatId},
      defaultChoice: 'cancel',
      timeout: _promptTimeout,
      until: until,
      // Plain text is the default on the wire too, so it is left out.
      inputType: switch (inputType) {
        UiTextInputType.text => null,
        UiTextInputType.password => UiInputType.password,
        UiTextInputType.select => UiInputType.select,
      },
      options: inputType == UiTextInputType.select
          ? <UiInputOption>[
              for (final option in options)
                UiInputOption(value: option.value, label: option.label),
            ]
          : null,
    );
    if (response.choice != 'allow') return null;
    // The core's contract, and what mobile does: the value unchanged, and
    // nothing for an empty one. A passphrase can begin or end with a space.
    final text = response.text;
    if (text == null || text.isEmpty) return null;
    // Only a value that was offered: a stale card must not answer with
    // something the server never listed.
    if (inputType == UiTextInputType.select &&
        !options.any((option) => option.value == text)) {
      return null;
    }
    return text;
  }

  /// Asks whether an MCP tool may run, and how long the answer holds.
  ///
  /// The four answers mobile offers: `allow` (once), `allowSession`,
  /// `allowAlways`, or anything else, which denies. Unanswered for
  /// [timeout], it is denied, as the core's own approvals are, and once
  /// [until] completes (the approval ended) it is taken back, denied.
  Future<String> askMcpApproval({
    required String serverName,
    required String toolName,
    required String argumentsJson,
    String? chatId,
    Duration? timeout,
    Future<void>? until,
  }) async {
    final response = await _ask(
      UiRequestKind.mcpApproval,
      messageCode: 'mcp.approval',
      args: <String, String>{'serverName': serverName, 'toolName': toolName},
      // [chatId], the chat the run waits in: a window alerts in it.
      detail: <String, dynamic>{'arguments': argumentsJson, 'chatId': ?chatId},
      timeout: timeout,
      until: until,
    );
    return response.choice;
  }

  /// Asks, for the app's own open chat [chatId], whether an MCP tool may
  /// run: [askMcpApproval]'s card, with the chat in `detail.chatId`. A
  /// window's answer, or null once [until] completes first (the app no
  /// longer holds the approval): never a default. [saveFailed]: asked again
  /// because a window's Always could not be saved, which the card says
  /// (`detail.askedAgain: saveFailed`); asked again for any other reason, it
  /// says nothing.
  Future<String?> askAppMcpApproval({
    required String chatId,
    required String serverName,
    required String toolName,
    required String argumentsJson,
    bool saveFailed = false,
    required Future<void> until,
  }) => _askForAppChat(
    UiRequestKind.mcpApproval,
    chatId: chatId,
    messageCode: 'mcp.approval',
    args: <String, String>{'serverName': serverName, 'toolName': toolName},
    detail: <String, dynamic>{
      'arguments': argumentsJson,
      if (saveFailed) 'askedAgain': 'saveFailed',
    },
    until: until,
  );

  /// Asks whether an Open WebUI tool may run: a tool approval the server
  /// raised mid-turn. Unanswered, it is denied.
  Future<bool> askToolApproval({
    required String title,
    String message = '',
  }) async {
    final response = await _ask(
      UiRequestKind.toolApproval,
      args: <String, String>{'title': title, 'message': message},
    );
    return response.choice == 'allow';
  }

  /// Whether a window is there to answer: without one a question takes its
  /// default at once.
  bool get canAsk => _events.subscriberCount > 0;

  /// True once a window is there to answer, at once when one is; false
  /// when [until] completes first.
  Future<bool> windowBack(Future<void> until) async {
    if (canAsk) return true;
    return _events.attachBefore(until);
  }

  /// Puts [card], one card of a paused LibreChat run in [chatId], to the
  /// windows: a tool call with the decisions its server allows, or a
  /// question with its choices. [last] says what became of the last
  /// answers, and [heldBack] why, when Tailscale held them back
  /// ([sentOrHeldBack]); [refusal] why the last answer was not taken, with
  /// what was [typed]. [until] completing (the turn ended, another account in
  /// charge) takes the card back. [answered] says whether a window answered, rather
  /// than the card being settled with its default, which decides nothing.
  /// [actionId] is the pause's own (`detail.actionId`): the same for every
  /// card of one pause and each time one is put again, another for another
  /// run's pause, so a window keeps what was typed for a card only with it.
  /// Once the answer is sent, or is not to be, [answerIsOver] is told of [requestId].
  Future<({String requestId, String choice, String? text, bool answered})>
  askLibreChatPause({
    required String chatId,
    required LibreChatPauseCard card,
    String? actionId,
    LastAnswer? last,
    Map<String, String>? heldBack,
    LibreChatPauseStep? refusal,
    String? typed,
    Future<void>? until,
  }) async {
    final progress = card.count > 1 ? '${card.index + 1}/${card.count}' : null;
    final marks = <String, dynamic>{
      'actionId': ?actionId,
      ...lastAnswerDetail(last),
      'heldBack': ?heldBack,
      'refusal': ?refusal?.name,
      'typed': ?typed,
    };
    final (:response, :answered) = switch (card) {
      LibreChatToolCard() => await _askReadingWho(
        UiRequestKind.libreChatToolCall,
        messageCode: 'librechat.toolCall',
        args: <String, String>{
          'title': card.request.name,
          'message': card.request.description ?? '',
          'chatId': chatId,
          'progress': ?progress,
        },
        detail: <String, dynamic>{
          'arguments': ?card.argumentsText,
          'editableArguments': card.editableArguments,
          'allowedDecisions': [
            for (final decision in card.allowed) decision.name,
          ],
          'chatId': chatId,
          ...marks,
        },
        defaultChoice: 'none',
        until: until,
      ),
      LibreChatQuestionCard() => await _askReadingWho(
        UiRequestKind.libreChatQuestion,
        messageCode: 'librechat.question',
        args: <String, String>{
          'title': card.question,
          'chatId': chatId,
          'progress': ?progress,
        },
        detail: <String, dynamic>{
          'question': card.question,
          'description': ?card.description,
          'options': [
            for (final choice in card.choices)
              <String, String>{'label': choice.label, 'value': choice.value},
          ],
          'multiSelect': card.multiSelect,
          'chatId': chatId,
          ...marks,
        },
        defaultChoice: 'none',
        until: until,
      ),
    };
    return (
      requestId: response.requestId,
      choice: response.choice,
      text: response.text,
      answered: answered,
    );
  }

  /// Asks whether an MCP App in a chat may call one of its server's tools,
  /// as mobile asks before every call. Unanswered, it is refused.
  Future<bool> askMcpAppToolCall({
    required String serverName,
    required String toolName,
    required String argumentsJson,
    String? chatId,
    Future<void>? until,
  }) async {
    final response = await _ask(
      UiRequestKind.mcpAppToolCall,
      messageCode: 'mcpApp.toolCall',
      args: <String, String>{'serverName': serverName, 'toolName': toolName},
      detail: <String, dynamic>{'arguments': argumentsJson, 'chatId': ?chatId},
      until: until,
    );
    return response.choice == 'allow';
  }

  /// Asks whether to open [url], a page an MCP App asked for: an app can
  /// ask at any time, not only when the user clicked something.
  /// [until] completing (the app closed) takes the question back: it is
  /// settled as refused and every window closes its card.
  Future<bool> askMcpAppOpenLink({
    required String url,
    String? chatId,
    Future<void>? until,
  }) async {
    final response = await _ask(
      UiRequestKind.mcpAppOpenLink,
      messageCode: 'mcpApp.openLink',
      args: <String, String>{'url': url},
      detail: <String, dynamic>{'chatId': ?chatId},
      until: until,
    );
    return response.choice == 'allow';
  }

  /// Asks whether a Hermes agent may go on with what it wants to do:
  /// run a command, write a file. [choices] are the agent's own -- `once`,
  /// `session`, `always`, `deny`. A paid
  /// tool's [cost] (`{price, approximate, note, spent, limit, server,
  /// overLimit}`) shows as chips on the card. A folder or a site Hermes
  /// asks to reach comes with its [approvalKind] (`access`, `network`) and,
  /// for a folder, its [access] (`read`, `read_write`), as the core
  /// validated them, so the card words it as one: its [summary] is the
  /// folder or site. It waits for a window, also after the last one goes, and
  /// gives null once [until] completes first: never a default.
  ///
  /// [heldBack]: it is asked again, as Tailscale held the last answer back
  /// ([sentOrHeldBack]). [last]: what became of the last answer otherwise.
  Future<String?> askHermesApproval({
    required String summary,
    // How many characters it leaves out.
    int summaryHidden = 0,
    bool summaryPartHidden = false,
    required List<String> choices,
    Map<String, dynamic>? cost,
    String? approvalKind,
    String? access,
    Map<String, String>? heldBack,
    LastAnswer? last,
    String? chatId,
    Future<void>? until,
  }) async {
    final (:response, :answered) = await _askReadingWho(
      UiRequestKind.hermesDecision,
      messageCode: 'hermes.approval',
      args: <String, String>{'summary': summary},
      detail: <String, dynamic>{
        'chatId': ?chatId,
        'choices': choices,
        'cost': ?cost,
        if (summaryHidden > 0) 'summaryHidden': summaryHidden,
        if (summaryPartHidden) 'summaryPartHidden': true,
        'approvalKind': ?approvalKind,
        'access': ?access,
        'heldBack': ?heldBack,
        ...lastAnswerDetail(last),
      },
      defaultChoice: 'none',
      until: until,
      held: true,
    );
    if (!answered) return null;
    if (response.choice == UiRequestDetail.again) return last?.given;
    return choices.contains(response.choice) ? response.choice : 'deny';
  }

  /// Asks, for the app's own open chat [chatId], whether a Hermes agent may
  /// go on: [askHermesApproval]'s card, with the chat in `detail.chatId`.
  /// [choices] are the ones offered, none when Hermes offered none (then the
  /// card offers Approve, `once`, and Deny). A window's choice (anything
  /// not offered denies), or null once [until] completes first: never a
  /// default.
  Future<String?> askAppHermesApproval({
    required String chatId,
    required String summary,
    // How many characters it leaves out.
    int summaryHidden = 0,
    bool summaryPartHidden = false,
    required List<String> choices,
    Map<String, dynamic>? cost,
    String? approvalKind,
    String? access,
    Map<String, String>? heldBack,
    LastAnswer? last,
    required Future<void> until,
  }) async {
    final choice = await _askForAppChat(
      UiRequestKind.hermesDecision,
      chatId: chatId,
      messageCode: 'hermes.approval',
      args: <String, String>{'summary': summary},
      detail: <String, dynamic>{
        'choices': choices,
        'cost': ?cost,
        if (summaryHidden > 0) 'summaryHidden': summaryHidden,
        if (summaryPartHidden) 'summaryPartHidden': true,
        'approvalKind': ?approvalKind,
        'access': ?access,
        'heldBack': ?heldBack,
        ...lastAnswerDetail(last),
      },
      until: until,
    );
    if (choice == null) return null;
    if (choice == UiRequestDetail.again) return last?.given;
    final offered = choices.isEmpty ? const <String>['once', 'deny'] : choices;
    return offered.contains(choice) ? choice : 'deny';
  }

  /// Asks whether to switch Hermes chat [chatId] to [model], a model Hermes
  /// holds for the user's confirmation, and send the waiting message: true
  /// to switch, false to keep the current model. The question is that
  /// chat's: windows show and answer it with that chat only. Null when
  /// nobody answered (no window, the prompt timed out, or [until]
  /// completed: the send was stopped): core then refuses the switch, as it
  /// does with no prompt bound. [reason] is Hermes' own, as it gave it; the
  /// window words the rest.
  Future<bool?> askHermesModelSwitch({
    required String model,
    required String chatId,
    String? reason,
    Future<void>? until,
  }) async {
    final response = await _ask(
      UiRequestKind.hermesModelSwitch,
      messageCode: 'hermes.modelSwitch',
      args: <String, String>{
        'model': model,
        if (reason != null && reason.trim().isNotEmpty) 'reason': reason,
      },
      detail: <String, dynamic>{'chatId': chatId},
      defaultChoice: 'cancel',
      timeout: _promptTimeout,
      until: until,
    );
    return switch (response.choice) {
      'allow' => true,
      'deny' => false,
      _ => null,
    };
  }

  /// Asks the windows something whose answer arrives some other way (a
  /// Hermes question answered with `hermes.decisions.answer`): the request
  /// goes out like any other, and [settle] takes it away once answered.
  /// The future completes with the window's dismissal, the timeout's
  /// default, or [settle]'s choice. [held]: the app's own open chat asks it,
  /// so it waits for a window as [_askForAppChat]'s requests do.
  ({String requestId, Future<UiResponse> answer}) open(
    UiRequestKind kind, {
    required String messageCode,
    Map<String, String> args = const <String, String>{},
    Map<String, dynamic> detail = const <String, dynamic>{},
    Duration? timeout,
    String defaultChoice = 'deny',
    Future<void>? until,
    bool held = false,
  }) => _open(
    kind,
    args: args,
    messageCode: messageCode,
    detail: detail,
    defaultChoice: defaultChoice,
    timeout: timeout,
    until: until,
    held: held,
  );

  /// Settles [requestId] with [choice] and tells every window, as an answer
  /// through `ui.respond` would. False when nothing waits for it.
  bool settle(String requestId, {String choice = 'allow'}) =>
      respond(UiResponse(requestId: requestId, choice: choice));

  @override
  void notify(
    UiNoticeLevel level,
    String message, {
    bool Function()? whileMeant,
    bool foreignWords = false,
  }) {
    _events.emit(
      ConduitEventSpecs.notifyShow,
      Notice(
        level: switch (level) {
          UiNoticeLevel.info => NoticeLevel.info,
          UiNoticeLevel.success => NoticeLevel.success,
          UiNoticeLevel.warning => NoticeLevel.warning,
          UiNoticeLevel.error => NoticeLevel.error,
        },
        message: message,
      ),
    );
  }

  Future<UiResponse> _ask(
    UiRequestKind kind, {
    required Map<String, String> args,
    // By default the server wrote this text, so it arrives as prose in
    // `messageArgs`. The code tells the renderer that is what it is
    // looking at.
    String messageCode = 'server.prompt',
    Map<String, dynamic> detail = const <String, dynamic>{},
    String defaultChoice = 'deny',
    Duration? timeout,
    UiInputType? inputType,
    List<UiInputOption>? options,
    Future<void>? until,
  }) => _open(
    kind,
    args: args,
    messageCode: messageCode,
    detail: detail,
    defaultChoice: defaultChoice,
    timeout: timeout,
    inputType: inputType,
    options: options,
    until: until,
  ).answer;

  /// [_ask], and whether a window answered rather than the default settling
  /// the question.
  Future<({UiResponse response, bool answered})> _askReadingWho(
    UiRequestKind kind, {
    required Map<String, String> args,
    required String messageCode,
    required Map<String, dynamic> detail,
    required String defaultChoice,
    Duration? timeout,
    Future<void>? until,
    bool held = false,
  }) async {
    final open = _open(
      kind,
      args: args,
      messageCode: messageCode,
      detail: detail,
      defaultChoice: defaultChoice,
      timeout: timeout,
      until: until,
      held: held,
    );
    final response = await open.answer;
    return (
      response: response,
      answered: _answeredByWindow.remove(open.requestId),
    );
  }

  /// A request of the app's own open chat [chatId]: it waits for a window,
  /// with no window there yet or after the last one goes, and is taken back
  /// only when [until] completes. The window's choice, or null then.
  Future<String?> _askForAppChat(
    UiRequestKind kind, {
    required String chatId,
    required String messageCode,
    required Map<String, String> args,
    required Map<String, dynamic> detail,
    required Future<void> until,
  }) async {
    final open = _open(
      kind,
      args: args,
      messageCode: messageCode,
      detail: <String, dynamic>{...detail, 'chatId': chatId},
      // Nothing is applied in a person's place.
      defaultChoice: 'none',
      until: until,
      held: true,
    );
    final response = await open.answer;
    return _answeredByWindow.remove(open.requestId) ? response.choice : null;
  }

  /// [until]: what asked can stop (an MCP App, a turn); once it completes
  /// the question goes, answered with [defaultChoice]. [held]: no default
  /// settles it otherwise ([_held]).
  ({String requestId, Future<UiResponse> answer}) _open(
    UiRequestKind kind, {
    required Map<String, String> args,
    required String messageCode,
    required Map<String, dynamic> detail,
    required String defaultChoice,
    Duration? timeout,
    UiInputType? inputType,
    List<UiInputOption>? options,
    Future<void>? until,
    bool held = false,
  }) {
    final request = _named(
      UiRequest(
        requestId: _uuid.v4(),
        kind: kind,
        messageCode: messageCode,
        messageArgs: args,
        detail: detail,
        timeoutMs: timeout?.inMilliseconds,
        defaultChoice: defaultChoice,
        inputType: inputType,
        options: options,
      ),
    );
    // Nobody to ask means the conservative answer, now. Waiting would hang
    // the turn on a question that cannot be seen.
    if (_events.subscriberCount == 0 && !held) {
      return (
        requestId: request.requestId,
        answer: Future<UiResponse>.value(
          UiResponse(requestId: request.requestId, choice: defaultChoice),
        ),
      );
    }

    final answer = Completer<UiResponse>();
    _pending[request.requestId] = (request: request, answer: answer);
    if (held) _held.add(request.requestId);
    callWaitsForPerson(answer.future);
    _events.emit(ConduitEventSpecs.uiRequest, request);
    // What asked is gone: the question goes with it, answered as refused.
    unawaited(
      until?.then((_) {
        _held.remove(request.requestId);
        _deadlines.remove(request.requestId)?.cancel();
        if (_pending.remove(request.requestId) == null) {
          return answerIsOver(request.requestId);
        }
        _publishSettled(request.requestId);
        if (!answer.isCompleted) {
          answer.complete(
            UiResponse(requestId: request.requestId, choice: defaultChoice),
          );
        }
      }),
    );

    if (timeout != null) {
      _deadlines[request.requestId] = Timer(
        timeout,
        () => _expire(request.requestId),
      );
    }
    return (requestId: request.requestId, answer: answer.future);
  }

  /// Gives [requestId] [timeout] from now before it takes its default, as
  /// the same request: a question that now waits longer than when it was
  /// put. False when nothing with a timeout waits for it. A request already
  /// sent keeps the `timeoutMs` it was sent with, as no event moves it; one
  /// sent again (to a window that subscribes later) carries the new one. A
  /// request ends at its `ui.settled`, never before.
  bool extend(String requestId, Duration timeout) {
    final entry = _pending[requestId];
    final deadline = _deadlines[requestId];
    if (entry == null || deadline == null) return false;
    deadline.cancel();
    _deadlines[requestId] = Timer(timeout, () => _expire(requestId));
    _pending[requestId] = (
      request: entry.request.copyWith(timeoutMs: timeout.inMilliseconds),
      answer: entry.answer,
    );
    return true;
  }

  /// Puts [requestId] to the windows again with [detail], as the same
  /// request: its answer, deadline and hold stay. Nothing is sent when its
  /// detail is unchanged, or nothing waits for it.
  bool refresh(String requestId, Map<String, dynamic> detail) {
    final entry = _pending[requestId];
    if (entry == null) return false;
    final request = _named(entry.request.copyWith(detail: detail));
    if (const DeepCollectionEquality().equals(
      entry.request.detail,
      request.detail,
    )) {
      return false;
    }
    _pending[requestId] = (request: request, answer: entry.answer);
    _events.emit(ConduitEventSpecs.uiRequest, request);
    return true;
  }

  /// [requestId]'s timeout passed: it takes its default, and every window
  /// is told.
  void _expire(String requestId) {
    _deadlines.remove(requestId);
    _held.remove(requestId);
    final entry = _pending.remove(requestId);
    if (entry == null) return;
    _publishSettled(requestId);
    if (!entry.answer.isCompleted) {
      entry.answer.complete(
        UiResponse(requestId: requestId, choice: entry.request.defaultChoice),
      );
    }
  }

  /// Takes back, now, the cards of a paused LibreChat reply in [chatId]
  /// still waiting, each answered with its default (which decides nothing):
  /// every window is told before anything the caller puts next. So do those whose
  /// answer is on its way.
  void withdrawLibreChatCards(String chatId) {
    for (final MapEntry(key: id, value: request) in _sending.entries.toList()) {
      if (request.messageArgs['chatId'] == chatId) answerIsOver(id);
    }
    final waiting = [
      for (final open in _pending.values)
        if ((open.request.kind == UiRequestKind.libreChatToolCall ||
                open.request.kind == UiRequestKind.libreChatQuestion) &&
            open.request.messageArgs['chatId'] == chatId)
          open,
    ];
    for (final open in waiting) {
      final id = open.request.requestId;
      _pending.remove(id);
      _deadlines.remove(id)?.cancel();
      _publishSettled(id);
      if (!open.answer.isCompleted) {
        open.answer.complete(
          UiResponse(requestId: id, choice: open.request.defaultChoice),
        );
      }
    }
  }

  /// Tells every window the question is settled, so the ones that did not
  /// answer close their card instead of offering a choice that no longer
  /// counts.
  void _publishSettled(String requestId) => _events.emit(
    ConduitEventSpecs.uiSettled,
    UiSettled(requestId: requestId),
  );
}
