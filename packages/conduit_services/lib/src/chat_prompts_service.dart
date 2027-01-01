import 'dart:async';

import 'package:conduit_core/features/chat/composer/openwebui_prompt_answers.dart';
import 'package:conduit_core/features/chat/providers/openwebui_prompt_resolution.dart';
import 'package:conduit_core/features/chat/services/answer_arrival.dart';
import 'package:conduit_core/models/chat_message.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit_core/utils/debug_logger.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import 'event_bus.dart';

/// Finds the prompt Open WebUI saved in [chatId]'s stored transcript (a
/// tool approval or `ask_user` waiting on its call), or null.
typedef StoredPromptLookup =
    Future<OpenWebUiPendingToolPrompt?> Function(String chatId);

/// Resolves a saved prompt on the server and resumes the turn it paused.
typedef StoredPromptResolver =
    Future<void> Function(
      String chatId,
      OpenWebUiPendingToolPrompt pending,
      OpenWebUiToolCallAction action,
      Map<String, dynamic>? answers,
    );

/// Open WebUI's questions and approvals, one at most per chat, as the
/// mobile app's composer overlay shows them (`OpenWebUiPromptOverlay`): the
/// card a window docks above that chat's composer.
///
/// Two sources, answered differently:
///
/// * **Live** prompts Open WebUI raised over the socket during a turn
///   (`request:user_input`, `confirmation`, an MCP server's
///   `request:elicitation`), which the core holds in the chat's scope;
///   [offerLive] hands over how to answer them.
/// * **Saved** prompts: a tool call the server paused on (a tool needing
///   approval, `ask_user` in a saved chat, a coding agent's request), kept in
///   the answer itself. They wait until answered, from this app or another,
///   so a chat opened later still finds one ([get] looks it up), and
///   answering it resolves the call on the server and resumes the answer
///   ([StoredPromptResolver]).
///
/// A change goes out as `chatPrompts.changed`, scoped to the chat.
final class ChatPromptsService {
  ChatPromptsService(this._events);

  final EventBus _events;

  /// Set by the turns service, which owns the chats' scopes.
  StoredPromptLookup? storedPrompt;
  StoredPromptResolver? resolveStored;

  /// Told of each change of [waitingChatIds].
  void Function(Set<String> chatIds)? onWaiting;

  /// The chats a prompt waits in, as far as this service can tell: a live
  /// one, held or behind a saved one, or a saved one while its chat is
  /// followed. A saved prompt that is nobody's can be answered on another
  /// device unheard; Open WebUI says which chats those wait in (0.13 and
  /// later).
  Set<String> get waitingChatIds => {
    for (final MapEntry(key: chatId, value: held) in _held.entries)
      if (held.stored == null ||
          held.by != null ||
          _waiting.containsKey(chatId))
        chatId,
  };

  final Map<String, _Held> _held = <String, _Held>{};

  /// Live prompts waiting behind a saved one held for the same chat: the app's
  /// page shows the saved one first, and the live one once that has gone,
  /// still answerable ([_drop]).
  final Map<String, _Held> _waiting = <String, _Held>{};

  /// Counts [clear]s: a stored chat read before one is another account's.
  int _clears = 0;

  /// The prompt [chatId] has now, if any.
  ChatPromptDto? current(String chatId) => _held[chatId]?.dto;

  /// Whether [chatId]'s prompt is one saved in an answer.
  bool holdsStored(String chatId) => _held[chatId]?.stored != null;

  /// A prompt raised over the socket in [chatId]: [onAnswer] takes an
  /// `askUser` prompt's answers in Open WebUI's shape, [onDecide] the
  /// decision on the others (or that the questions were declined),
  /// [onElicit] an MCP server's request's answer in Open WebUI's shape.
  /// [by] is the session that offers it ([release]). While a saved prompt
  /// is held for [chatId] it waits behind it. [expiresAt] is when the server
  /// stops waiting, kept from the prompt's arrival when it is offered again;
  /// by default its timeout from now. [reconnecting]: a form whose
  /// connection went, shown but not answerable until Open WebUI sends it
  /// again.
  void offerLive(
    String chatId,
    OpenWebUiComposerPrompt prompt, {
    required void Function(Map<String, dynamic> answers) onAnswer,
    required void Function(bool approved) onDecide,
    void Function(Map<String, dynamic> response)? onElicit,
    Object? by,
    DateTime? expiresAt,
    bool reconnecting = false,
  }) {
    final held = _Held(
      prompt: prompt,
      dto: _dto(
        chatId,
        prompt,
        expiresAt: expiresAt ?? DateTime.now().add(prompt.timeout),
        reconnecting: reconnecting,
      ),
      onAnswer: onAnswer,
      onDecide: onDecide,
      onElicit: onElicit,
      by: by,
    );
    if (_held[chatId]?.stored != null) {
      _waiting[chatId] = held;
      onWaiting?.call(waitingChatIds);
      return;
    }
    _hold(chatId, held);
  }

  /// A prompt the server saved in [chatId]'s answer. Offered again by the
  /// session [by] (a turn that waits on it), it is that session's from now
  /// on, whoever offered it first.
  void offerStored(
    String chatId,
    OpenWebUiPendingToolPrompt pending, {
    Object? by,
  }) {
    final held = _held[chatId];
    if (held != null && held.prompt.identity == pending.prompt.identity) {
      if (by != null) _follow(held, by);
      return;
    }
    // A live prompt held now waits behind the saved one.
    if (held != null && held.stored == null) _waiting[chatId] = held;
    _hold(
      chatId,
      _Held(
        prompt: pending.prompt,
        dto: _dto(chatId, pending.prompt),
        stored: pending,
        by: by,
      ),
    );
  }

  /// The prompt saved in [chatId] as the chat [by] follows now has it
  /// ([pending]), or none: offered once, and its card goes once the chat
  /// no longer has it (answered there, or on another device). A saved
  /// prompt a session still open offered is that session's
  /// ([settleAnswered] still takes it away once answered); one a read found
  /// ([get]), or whose session has closed ([release]), is nobody's, and
  /// follows the chat. A live prompt held now waits behind the saved one.
  void followStored(
    String chatId,
    OpenWebUiPendingToolPrompt? pending, {
    required Object by,
  }) {
    final held = _held[chatId];
    // Another open session's saved prompt is its own; a live one waits
    // behind this saved one ([offerStored]).
    if (held != null &&
        held.stored != null &&
        held.by != null &&
        !identical(held.by, by)) {
      return;
    }
    if (pending != null) {
      if (held != null && held.prompt.identity == pending.prompt.identity) {
        _follow(held, by);
        return;
      }
      return offerStored(chatId, pending, by: by);
    }
    if (held?.stored case final stored?) {
      withdraw(chatId, stored.prompt.identity);
    }
  }

  /// [messages] are [chatId]'s as a session follows them: a saved prompt
  /// whose answer they hold, with its call no longer waiting there, has
  /// been answered (here, on the app's own card, or on another device),
  /// whichever session offered it, and its card goes. One whose answer they
  /// do not hold yet stays.
  void settleAnswered(String chatId, List<ChatMessage> messages) {
    final held = _held[chatId];
    final stored = held?.stored;
    if (held == null || stored == null || held.resolving) return;
    final answer = messages.where((m) => m.id == stored.messageId).lastOrNull;
    if (answer == null) return;
    final waiting = findPendingOpenWebUiToolPrompt(<ChatMessage>[answer]);
    if (waiting?.prompt.identity == held.prompt.identity) return;
    _drop(chatId);
  }

  /// [chatId]'s prompt [identity] is settled (answered, timed out,
  /// cancelled by the server): its card goes.
  void withdraw(String chatId, String identity) {
    if (_waiting[chatId]?.prompt.identity == identity) {
      _waiting.remove(chatId);
      onWaiting?.call(waitingChatIds);
      return;
    }
    final held = _held[chatId];
    if (held == null || held.prompt.identity != identity) return;
    _drop(chatId);
  }

  /// The session [by] has closed: what it offered is nobody's from now on.
  /// A live prompt goes, as nothing can answer it any more (its session
  /// answered it with its default as it closed). A saved one stays offered,
  /// as the server still waits on it, unless [keepStored] is false (the
  /// app's open chat, left: not answered through it).
  void release(Object by, {required bool keepStored}) {
    _waiting.removeWhere((_, held) => identical(held.by, by));
    for (final entry in _held.entries.toList()) {
      final held = entry.value;
      if (!identical(held.by, by)) continue;
      if (keepStored && held.stored != null) {
        _follow(held, null);
      } else {
        _drop(entry.key);
      }
    }
    onWaiting?.call(waitingChatIds);
  }

  /// A chat's id changed under its prompt (a new chat saved by the server).
  void remap(String fromId, String toId) {
    // The same cards move, so an answer on its way finds its card under the
    // new id ([_resolve]).
    if (_waiting.remove(fromId) case final waiting?) {
      _waiting[toId] = waiting..dto = waiting.dto.copyWith(chatId: toId);
    }
    final held = _held.remove(fromId);
    if (held == null) return;
    _held[toId] = held..dto = held.dto.copyWith(chatId: toId);
    _publish(fromId);
    _publish(toId);
  }

  /// Every prompt goes: the account changed.
  void clear() {
    _clears++;
    final chats = _held.keys.toList();
    _held.clear();
    _waiting.clear();
    for (final chatId in chats) {
      _publish(chatId);
    }
  }

  /// `chatPrompts.get`: the live prompt, else the one saved in the stored
  /// transcript (looked up again each time, as another device may have
  /// answered it).
  Future<ChatPromptState> get(ChatPromptRef ref) async {
    final chatId = ref.chatId;
    final held = _held[chatId];
    if (held != null && held.stored == null) {
      return ChatPromptState(chatId: chatId, prompt: held.dto);
    }
    if (held?.resolving ?? false) {
      return ChatPromptState(chatId: chatId, prompt: held!.dto);
    }
    final clears = _clears;
    OpenWebUiPendingToolPrompt? stored;
    try {
      stored = await storedPrompt?.call(chatId);
    } on Object catch (error, stackTrace) {
      DebugLogger.error(
        'stored-prompt-lookup-failed',
        scope: 'daemon/chat-prompts',
        error: error,
        stackTrace: stackTrace,
      );
      return ChatPromptState(chatId: chatId, prompt: held?.dto);
    }
    // The account changed while the stored chat was read: what it found is
    // the last account's, and is neither shown nor held.
    if (clears != _clears) return ChatPromptState(chatId: chatId);
    final now = _held[chatId];
    if (now != null && now.stored == null) {
      // A live prompt arrived meanwhile.
      return ChatPromptState(chatId: chatId, prompt: now.dto);
    }
    if (stored == null) {
      if (now != null) _drop(chatId);
      // A live prompt that waited behind the saved one is offered now.
      return ChatPromptState(chatId: chatId, prompt: _held[chatId]?.dto);
    }
    offerStored(chatId, stored);
    return ChatPromptState(chatId: chatId, prompt: _held[chatId]?.dto);
  }

  /// `chatPrompts.answer`: an `askUser` prompt's questions answered.
  Future<AcceptedResult> answer(ChatPromptAnswer request) async {
    final held = _held[request.chatId];
    if (held == null ||
        held.prompt.identity != request.promptId ||
        held.prompt.kind != OpenWebUiComposerPromptKind.askUser) {
      return const AcceptedResult(accepted: false);
    }
    final answers = OpenWebUiPromptAnswers(held.prompt);
    for (final item in request.answers) {
      final question = held.prompt.questions
          .where((q) => q.id == item.questionId)
          .firstOrNull;
      if (question == null) continue;
      final index = item.optionIndex;
      final text = item.text?.trim() ?? '';
      if (index != null && index >= 0 && index < question.options.length) {
        answers.selectOption(question, question.options[index], index);
      } else if (text.isNotEmpty && question.allowOther) {
        answers.updateOther(question, text);
      }
    }
    if (!answers.complete) {
      throw const RpcError(
        code: ConduitErrorCodes.invalidParams,
        debugMessage: 'every question needs an answer',
      );
    }
    final submission = answers.submission();
    if (held.stored case final pending?) {
      return AcceptedResult(
        accepted: await _resolve(
          request.chatId,
          held,
          pending,
          OpenWebUiToolCallAction.answer,
          submission,
        ),
      );
    } else {
      _drop(request.chatId);
      held.onAnswer?.call(submission);
    }
    return const AcceptedResult(accepted: true);
  }

  /// `chatPrompts.decide`: an approval or confirmation answered, or the
  /// questions declined.
  Future<AcceptedResult> decide(ChatPromptDecision request) async {
    final held = _held[request.chatId];
    if (held == null || held.prompt.identity != request.promptId) {
      return const AcceptedResult(accepted: false);
    }
    if (held.stored case final pending?) {
      return AcceptedResult(
        accepted: await _resolve(
          request.chatId,
          held,
          pending,
          openWebUiDecisionAction(held.prompt, request.approved),
          null,
        ),
      );
    } else {
      _drop(request.chatId);
      held.onDecide?.call(request.approved);
    }
    return const AcceptedResult(accepted: true);
  }

  /// `chatPrompts.elicit`: an MCP server's request answered. An accept
  /// whose values do not pass names the first field that fails and keeps
  /// the request waiting. Nothing is taken while the form waits for its
  /// connection: it stays offered.
  ChatPromptElicitResult elicit(ChatPromptElicitation request) {
    final held = _held[request.chatId];
    final form = held?.prompt.elicitation;
    if (held == null ||
        held.stored != null ||
        form == null ||
        held.prompt.identity != request.promptId ||
        held.prompt.kind != OpenWebUiComposerPromptKind.elicitation ||
        held.dto.reconnecting) {
      return const ChatPromptElicitResult(accepted: false);
    }
    final Map<String, dynamic> response;
    switch (request.action) {
      case ChatElicitationAction.decline:
        response = OpenWebUiElicitation.declined;
      case ChatElicitationAction.cancel:
        response = OpenWebUiElicitation.cancelled;
      case ChatElicitationAction.accept:
        if (form.urlMode) {
          // The page was opened: there is nothing to send with it.
          response = const <String, dynamic>{'action': 'accept'};
          break;
        }
        if (!form.supported) {
          throw const RpcError(
            code: ConduitErrorCodes.invalidParams,
            debugMessage: 'this form can only be declined or cancelled',
          );
        }
        final check = checkOpenWebUiElicitation(
          form,
          <OpenWebUiElicitationValue>[
            for (final value in request.values)
              OpenWebUiElicitationValue(
                name: value.name,
                text: value.text,
                boolean: value.boolean,
                choices: value.choices,
              ),
          ],
        );
        final answer = check.answer;
        if (answer == null) {
          return ChatPromptElicitResult(
            accepted: false,
            invalidField: check.invalidField,
          );
        }
        response = answer;
    }
    _drop(request.chatId);
    held.onElicit?.call(response);
    return const ChatPromptElicitResult(accepted: true);
  }

  /// False where the server had settled it before, which takes the card, too.
  Future<bool> _resolve(
    String chatId,
    _Held held,
    OpenWebUiPendingToolPrompt pending,
    OpenWebUiToolCallAction action,
    Map<String, dynamic>? answers,
  ) async {
    final resolve = resolveStored;
    if (resolve == null) {
      throw const RpcError(
        code: ConduitErrorCodes.daemonUnavailable,
        debugMessage: 'the core is not up yet',
      );
    }
    if (held.resolving) {
      throw const RpcError(
        code: ConduitErrorCodes.conflict,
        debugMessage: 'that prompt is already being answered',
      );
    }
    held.resolving = true;
    var taken = true;
    try {
      await resolve(chatId, pending, action, answers);
    } on PromptAlreadySettled {
      taken = false;
    } on Object catch (error) {
      held.resolving = false;
      if (!answerMayHaveArrived(error)) rethrow;
      throw const RpcError(
        code: ConduitErrorCodes.connectionFailed,
        args: <String, String>{RpcErrorArgs.unconfirmed: 'true'},
        debugMessage: 'nothing says whether the answer arrived',
      );
    }
    // The server has it; the resumed answer takes the card's place, under
    // whatever id the chat has now.
    final now = _held.entries.where((e) => identical(e.value, held)).firstOrNull;
    if (now != null) _drop(now.key);
    return taken;
  }

  /// [chatId]'s prompt goes; a live one that waited behind it takes its
  /// place.
  void _drop(String chatId) {
    _held.remove(chatId);
    if (_waiting.remove(chatId) case final waiting?) _held[chatId] = waiting;
    _publish(chatId);
  }

  /// [held]'s saved prompt is [by]'s now, or nobody's.
  void _follow(_Held held, Object? by) {
    held.by = by;
    onWaiting?.call(waitingChatIds);
  }

  void _hold(String chatId, _Held held) {
    _held[chatId] = held;
    _publish(chatId);
  }

  void _publish(String chatId) {
    _events.emit(
      ConduitEventSpecs.chatPromptsChanged,
      ChatPromptState(chatId: chatId, prompt: _held[chatId]?.dto),
      scope: chatId,
    );
    onWaiting?.call(waitingChatIds);
  }

  static ChatPromptDto _dto(
    String chatId,
    OpenWebUiComposerPrompt prompt, {
    DateTime? expiresAt,
    bool reconnecting = false,
  }) => ChatPromptDto(
    id: prompt.identity,
    chatId: chatId,
    kind: switch (prompt.kind) {
      OpenWebUiComposerPromptKind.askUser => ChatPromptKind.askUser,
      OpenWebUiComposerPromptKind.toolApproval => ChatPromptKind.toolApproval,
      OpenWebUiComposerPromptKind.confirmation => ChatPromptKind.confirmation,
      OpenWebUiComposerPromptKind.elicitation => ChatPromptKind.elicitation,
    },
    title: prompt.title,
    message: prompt.message,
    questions: <ChatPromptQuestionDto>[
      for (final question in prompt.questions)
        ChatPromptQuestionDto(
          id: question.id,
          header: question.header,
          question: question.question,
          options: <ChatPromptOptionDto>[
            for (final option in question.options)
              ChatPromptOptionDto(
                label: option.label,
                description: option.description,
              ),
          ],
          allowOther: question.allowOther,
        ),
    ],
    expiresAtMs: expiresAt?.millisecondsSinceEpoch,
    elicitation: switch (prompt.elicitation) {
      final form? => _elicitationDto(form),
      null => null,
    },
    reconnecting: reconnecting,
  );

  static ChatElicitationDto _elicitationDto(
    OpenWebUiElicitation form,
  ) => ChatElicitationDto(
    url: form.url,
    supported: form.supported,
    fields: <ChatElicitationFieldDto>[
      for (final field in form.fields)
        ChatElicitationFieldDto(
          name: field.name,
          title: field.title,
          description: field.description,
          required: field.required,
          kind: switch (field.kind) {
            OpenWebUiElicitationFieldKind.text => ChatElicitationFieldKind.text,
            OpenWebUiElicitationFieldKind.number =>
              ChatElicitationFieldKind.number,
            OpenWebUiElicitationFieldKind.boolean =>
              ChatElicitationFieldKind.boolean,
            OpenWebUiElicitationFieldKind.choice =>
              ChatElicitationFieldKind.choice,
            OpenWebUiElicitationFieldKind.choices =>
              ChatElicitationFieldKind.choices,
          },
          format: switch (field.format) {
            OpenWebUiElicitationFormat.none => ChatElicitationFormat.none,
            OpenWebUiElicitationFormat.email => ChatElicitationFormat.email,
            OpenWebUiElicitationFormat.uri => ChatElicitationFormat.uri,
            OpenWebUiElicitationFormat.date => ChatElicitationFormat.date,
            OpenWebUiElicitationFormat.dateTime =>
              ChatElicitationFormat.dateTime,
          },
          integer: field.integer,
          options: <String>[for (final o in field.options) o.label],
          minLength: field.minLength,
          maxLength: field.maxLength,
          minimum: field.minimum?.toDouble(),
          maximum: field.maximum?.toDouble(),
          minItems: field.minItems,
          maxItems: field.maxItems,
          defaultText: switch (field.defaultValue) {
            final String text
                when field.kind == OpenWebUiElicitationFieldKind.text =>
              text,
            final num number
                when field.kind == OpenWebUiElicitationFieldKind.number =>
              number.toString(),
            _ => null,
          },
          defaultBoolean: field.kind == OpenWebUiElicitationFieldKind.boolean
              ? switch (field.defaultValue) {
                  final bool value => value,
                  _ => null,
                }
              : null,
          defaultChoices: field.defaultChoices,
        ),
    ],
  );
}

final class _Held {
  _Held({
    required this.prompt,
    required this.dto,
    this.stored,
    this.onAnswer,
    this.onDecide,
    this.onElicit,
    this.by,
  });

  final OpenWebUiComposerPrompt prompt;
  ChatPromptDto dto;

  /// Set for a prompt saved in the answer.
  final OpenWebUiPendingToolPrompt? stored;
  final void Function(Map<String, dynamic> answers)? onAnswer;
  final void Function(bool approved)? onDecide;
  final void Function(Map<String, dynamic> response)? onElicit;

  /// The session that offered it, while it is open; null for one a read
  /// found, or whose session has closed.
  Object? by;

  /// Its answer is on its way to the server.
  bool resolving = false;
}
