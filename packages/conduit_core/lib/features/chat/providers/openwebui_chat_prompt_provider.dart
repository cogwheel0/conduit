import 'dart:async';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/openwebui_ran_out_questions.dart';
import 'package:conduit_core/features/chat/providers/openwebui_waiting_forms.dart';
import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show
        activeConversationProvider,
        isActiveConversationInPlaceRemap,
        isTemporaryChat,
        shownChatsProvider;
import 'package:conduit_core/providers/host_ports.dart'
    show uiRequestPortProvider;
import 'package:conduit_core/services/openwebui_input_question.dart';
import 'package:conduit_core/services/socket_service.dart';
import 'package:conduit_core/utils/debug_logger.dart';

@visibleForTesting
Duration? debugOpenWebUiPromptTimeoutOverride;

@immutable
class OpenWebUiLivePromptState {
  const OpenWebUiLivePromptState({
    required this.conversationId,
    required this.prompt,
    required this.expiresAt,
    this.reconnecting = false,
  });

  final String conversationId;
  final OpenWebUiComposerPrompt prompt;

  /// When the server stops waiting, fixed when the prompt arrived: the same
  /// on every offer of it, however late the person comes back.
  final DateTime expiresAt;

  /// The connection it came over went, and the form waits for Open WebUI to
  /// send it again over the next one: nothing can answer it until then.
  final bool reconnecting;

  OpenWebUiLivePromptState _in(String conversationId) =>
      OpenWebUiLivePromptState(
        conversationId: conversationId,
        prompt: prompt,
        expiresAt: expiresAt,
        reconnecting: reconnecting,
      );

  OpenWebUiLivePromptState _reconnecting(bool reconnecting) =>
      OpenWebUiLivePromptState(
        conversationId: conversationId,
        prompt: prompt,
        expiresAt: expiresAt,
        reconnecting: reconnecting,
      );
}

/// What a live request is known by on the socket it came over
/// ([SocketService.onInteractionDone]): Open WebUI's `interaction_id`, or,
/// from a server that sends none, a key of our own made from [fallback],
/// which only that socket going ends.
String openWebUiInteractionKey(Map<String, dynamic> data, String fallback) {
  final named = data['interaction_id'];
  return named is String ? named : 'conduit:$fallback';
}

/// How long after the connection goes a form waits to be sent again: Open
/// WebUI waits that long for a joined session once it notices.
const Duration kOpenWebUiFormReconnectWait = Duration(seconds: 60);

/// The chats of the app's own page that a question or confirmation of Open
/// WebUI waits in, the one open or one the person left: the chat list marks
/// them. A form's are in `openWebUiWaitingFormsProvider`.
final openWebUiQuestionChatIdsProvider =
    NotifierProvider<OpenWebUiQuestionChats, Set<String>>(
      OpenWebUiQuestionChats.new,
    );

/// The chats the host asks a text question of Open WebUI's in: a dialog of its
/// own, and not in [openWebUiLivePromptProvider].
final openWebUiTextQuestionChatIdsProvider =
    NotifierProvider<OpenWebUiQuestionChats, Set<String>>(
      OpenWebUiQuestionChats.new,
    );

/// Whether Open WebUI asks the person something over the socket in the open
/// chat. It waits for that, and no message of the chat says so.
final openWebUiAsksHereProvider = Provider<bool>(openWebUiAsksHere);

bool openWebUiAsksHere(Ref ref) {
  final chatId = ref.watch(
    activeConversationProvider.select((chat) => chat?.id),
  );
  final held = ref.watch(
    openWebUiLivePromptProvider.select((prompt) => prompt?.conversationId),
  );
  return [?held, ...ref.watch(openWebUiTextQuestionChatIdsProvider)].any(
    (asks) =>
        asks == chatId || isActiveConversationInPlaceRemap(ref, asks, chatId),
  );
}

/// What became of the chat an answer's stream was started for.
enum OpenWebUiStreamChat {
  /// It is the one open.
  open,

  /// The person left it; the account is the same.
  left,

  /// The account or server it was in is not in use any more.
  gone,
}

class OpenWebUiQuestionChats extends Notifier<Set<String>> {
  @override
  Set<String> build() => const <String>{};

  void _put(Set<String> chats) {
    if (chats.length != state.length || !chats.containsAll(state)) {
      state = chats;
    }
  }
}

final openWebUiLivePromptProvider =
    NotifierProvider<OpenWebUiLivePromptNotifier, OpenWebUiLivePromptState?>(
      OpenWebUiLivePromptNotifier.new,
    );

class OpenWebUiLivePromptNotifier extends Notifier<OpenWebUiLivePromptState?> {
  Timer? _timeout;
  void Function(dynamic response)? _acknowledge;

  /// The kind of the prompt [_acknowledge] answers, kept apart from `state`:
  /// a prompt still waiting when the notifier is disposed is declined in its
  /// kind's terms, and `state` cannot be read while disposing.
  OpenWebUiComposerPromptKind? _pendingKind;

  /// Open WebUI's id for the request held (`interaction_id`), which the
  /// server's end of it names; for one from an Open WebUI older than those
  /// ids, a key of our own, which only the socket going ends.
  String? _interaction;

  /// Stops listening for the end of the request held on the socket it came
  /// over: the server saying so, or the socket going (it dropped, or a new
  /// token, another account or another route replaced it), after which no
  /// answer can reach the server. Kept apart from any answer's stream,
  /// which goes when the person leaves the chat.
  void Function()? _stopWatchingEnd;

  /// The form held joins its chat, and so outlives its connection: Open
  /// WebUI sends it again over the next one ([OpenWebUiWaitingForms]).
  bool _rejoins = false;

  /// The answer that asked the question held, when it is known. A server's
  /// form, which is kept and sent again by rules of its own, has none.
  String? _heldAnswerId;

  /// Where the form held is kept, and for which chat, for when this goes:
  /// `ref` can't be read by then.
  (OpenWebUiWaitingForms, String)? _keptIn;

  /// Who was signed in when the form held arrived.
  String? _heldUserId;

  /// The request held can't be answered any more: known as its socket says so,
  /// before the state may tell.
  bool _over = false;

  /// Gives up on a form whose connection went and that was not sent again.
  Timer? _reconnectWait;

  /// The form held as Open WebUI sent it, and the socket it came over: what
  /// it waits behind another chat's prompt with ([_stepAsideFor]).
  Map<String, dynamic>? _heldData;
  SocketService? _heldSocket;

  /// Questions and confirmations the person left unanswered in other chats,
  /// while another chat's prompt holds the one live place, by chat. Opening
  /// their chat brings them back ([_opened]).
  final Map<String, _LeftPrompt> _left = <String, _LeftPrompt>{};

  /// Text questions of chats the person has left. They are dialogs, not the
  /// one prompt a chat has, and wait beside it until their chat is opened.
  final List<_LeftText> _leftTexts = <_LeftText>[];

  /// The text questions the host is asking. They are its dialogs, not the
  /// prompt held, and end as that does.
  final Set<_TextQuestion> _textQuestions = <_TextQuestion>{};

  @override
  OpenWebUiLivePromptState? build() {
    ref.onDispose(() {
      _timeout?.cancel();
      _reconnectWait?.cancel();
      _unwatchEnd();
      _leaveForm();
      _respondToAbandonedPrompt();
      for (final chat in [..._left.keys]) {
        _letLeftGo(chat, answer: true);
      }
      for (final text in [..._leftTexts]) {
        _letTextGo(text, answer: true);
      }
      _cancelTextQuestions();
    });
    // Without this a question of a temporary chat would be left behind as the
    // chat's id is renewed.
    ref.listen<String?>(activeConversationProvider.select((chat) => chat?.id), (
      was,
      now,
    ) {
      if (!ref.read(openWebUiRanOutQuestionsProvider.exists) ||
          !isActiveConversationInPlaceRemap(ref, was, now)) {
        return;
      }
      unawaited(
        ref.read(openWebUiRanOutQuestionsProvider.notifier).moved(was!, now!),
      );
    });
    // The app's own chat only: a window's chat keeps nothing for another.
    if (ref.read(openWebUiFormsRejoinProvider)) {
      // A form that waited behind the prompt held takes its place once it has
      // gone.
      listenSelf((_, next) {
        scheduleMicrotask(() {
          if (!ref.mounted) return;
          _tellQuestionChats();
          if (next == null) _waitingForms()?.offerWaiting(_openChatId);
        });
      });
      ref.listen<String?>(
        activeConversationProvider.select((chat) => chat?.id),
        (was, now) => scheduleMicrotask(() {
          if (!ref.mounted) return;
          if (isActiveConversationInPlaceRemap(ref, was, now)) {
            _remapped(was!, now!);
          }
          _opened(_openChatId);
        }),
      );
    }
    return null;
  }

  /// A window shows [chatId] now, in a host whose own page has no chat open: a
  /// form that waits there takes the one live place. Not for a window that only
  /// looks again at what it shows.
  void windowOpened(String chatId) => _opened(chatId);

  /// The form of [chatId], left by its window's chat, waits for the one live
  /// place: it takes it where it is free, or held for a chat nobody sees.
  void placeWantedFor(String chatId) {
    final held = state;
    if (held == null) {
      _waitingForms()?.offerWaiting(chatId);
    } else if (_onlyThisShown(chatId, held.conversationId)) {
      _opened(chatId);
    }
  }

  String? get _openChatId => ref.read(activeConversationProvider)?.id;

  /// The open chat got another id in place: what waits there is its own still.
  void _remapped(String from, String to) {
    final held = state;
    if (held != null && held.conversationId == from) state = held._in(to);
    if (_left.remove(from) case final left?) _left[to] = left;
    for (final text in _leftTexts) {
      if (text.chat == from) text.chat = to;
    }
    for (final question in _textQuestions) {
      if (question.chat == from) question.chat = to;
    }
    _tellTextQuestions();
  }

  /// [open]: it came through the answer of the chat the person has open,
  /// which then takes the live place, as whatever is asked in that chat does.
  void handleSocketRequest({
    required String conversationId,
    required String type,
    required Map<String, dynamic> data,
    required void Function(dynamic response) acknowledge,
    SocketService? socket,
    bool open = false,
    String? answerId,
  }) {
    if (type == 'request:interaction:done') {
      final id = data['interaction_id'];
      if (id is String) {
        _ended(id, SocketInteractionEnd.server);
        for (final question in [..._textQuestions]) {
          if (question.interaction == id) {
            _textEnded(question, SocketInteractionEnd.server);
          }
        }
      }
      return;
    }
    if (type == 'input') {
      unawaited(
        _askText(conversationId, data, acknowledge, socket, answerId: answerId),
      );
      return;
    }
    // A form for a chat whose kept form Open WebUI has stopped waiting on
    // (its timers not run yet), by any route, sent again under its own id or
    // not: answered as expired, never given a new deadline, and a form held
    // for that chat ends with it.
    if (type == 'request:elicitation' &&
        (_waitingForms()?.expired(conversationId) ?? false)) {
      _safeAcknowledge(acknowledge, OpenWebUiElicitation.cancelled);
      final held = state;
      if (held != null &&
          held.conversationId == conversationId &&
          held.prompt.kind == OpenWebUiComposerPromptKind.elicitation) {
        cancel();
      }
      _waitingForms()?.forget(conversationId);
      return;
    }
    // Open WebUI sends a waiting form again, with its id, to the next
    // session that joins its chat: the same form, answered over the new
    // connection.
    final resentId = data['interaction_id'];
    if (type == 'request:elicitation' &&
        resentId is String &&
        state?.prompt.kind == OpenWebUiComposerPromptKind.elicitation &&
        _interaction == resentId) {
      _resent(acknowledge, socket);
      return;
    }
    if (type == 'request:elicitation' &&
        !open &&
        !(ref.read(openWebUiFormsRejoinProvider) &&
            _openChatId == conversationId) &&
        _waitBehind(conversationId, data, acknowledge, socket)) {
      return;
    }
    _letLeftGo(conversationId, answer: true);
    if (!_stepAsideFor(conversationId) && !_leaveWaiting(conversationId)) {
      cancel();
    }
    if (type == 'request:elicitation') {
      final elicitation = parseOpenWebUiElicitation(data);
      if (elicitation == null) {
        _safeAcknowledge(acknowledge, OpenWebUiElicitation.cancelled);
        return;
      }
      final prompt = OpenWebUiComposerPrompt(
        identity: 'live:${DateTime.now().microsecondsSinceEpoch}',
        kind: OpenWebUiComposerPromptKind.elicitation,
        title: elicitation.serverName,
        message: elicitation.message,
        elicitation: elicitation,
        timeout: _elicitationTimeout(data),
      );
      _hold(conversationId, prompt, acknowledge, data, socket);
      return;
    }
    final prompt = _question(type, data, acknowledge);
    if (prompt != null) {
      _hold(conversationId, prompt, acknowledge, data, socket);
      _heldAnswerId = answerId;
    }
  }

  /// The question or confirmation [data] asks; null, and answered so, when it
  /// is none that can be shown.
  OpenWebUiComposerPrompt? _question(
    String type,
    Map<String, dynamic> data,
    void Function(dynamic response) acknowledge,
  ) {
    final identity = 'live:${DateTime.now().microsecondsSinceEpoch}';
    if (type == 'request:user_input') {
      final prompt = parseOpenWebUiAskUserPrompt(data, identity: identity);
      if (prompt == null) {
        _safeAcknowledge(acknowledge, const <String, dynamic>{
          'error': 'Invalid user input request.',
        });
      }
      return prompt;
    }
    if (type == 'confirmation') {
      final text = openWebUiConfirmationText(data);
      return OpenWebUiComposerPrompt(
        identity: identity,
        kind: OpenWebUiComposerPromptKind.confirmation,
        title: text.title,
        message: text.message,
      );
    }
    _safeAcknowledge(acknowledge, const <String, dynamic>{
      'error': 'Unsupported input request.',
    });
    return null;
  }

  /// What Open WebUI asks in [conversationId] once the person has left it
  /// waits there, as what they left unanswered does, until they open it. A
  /// text question is asked, in its dialog, only then. False where it cannot
  /// wait: the chat is open, only here, or this host has no page of its own.
  bool waitInLeftChat({
    required String conversationId,
    required String type,
    required Map<String, dynamic> data,
    required void Function(dynamic response) acknowledge,
    SocketService? socket,
    String? answerId,
  }) {
    if (conversationId.isEmpty ||
        isTemporaryChat(conversationId) ||
        !ref.read(openWebUiFormsRejoinProvider) ||
        !ref.read(openWebUiLeftQuestionsProvider) ||
        ref.read(activeConversationProvider)?.id == conversationId) {
      return false;
    }
    final interaction = openWebUiInteractionKey(
      data,
      'left:$conversationId:${clock.now().microsecondsSinceEpoch}',
    );
    if (type == 'input') {
      _waitWithText(
        _LeftText(
          conversationId,
          data,
          acknowledge,
          interaction,
          socket,
          clock.now().add(_textTimeout),
          answerId,
        ),
      );
      return true;
    }
    if (type == 'request:elicitation') {
      final forms = _waitingForms();
      if (forms == null || parseOpenWebUiElicitation(data) == null) {
        return false;
      }
      // One kept past its time is ended below, never given a new one.
      if (!forms.expired(conversationId)) {
        forms.remember(
          conversationId,
          clock.now().add(_elicitationTimeout(data)),
        );
      }
    } else if (state?.conversationId != conversationId) {
      _letLeftGo(conversationId, answer: true);
      final prompt = _question(type, data, acknowledge);
      if (prompt == null) return true;
      _putAside(
        conversationId,
        _LeftPrompt(
          OpenWebUiLivePromptState(
            conversationId: conversationId,
            prompt: prompt,
            expiresAt: clock.now().add(prompt.timeout),
          ),
          acknowledge,
          interaction,
          socket,
          answerId,
        ),
      );
      return true;
    }
    handleSocketRequest(
      conversationId: conversationId,
      type: type,
      data: data,
      acknowledge: acknowledge,
      socket: socket,
      answerId: answerId,
    );
    return true;
  }

  /// How long a text question waits in a chat the person has left.
  static const Duration _textTimeout = Duration(minutes: 2);

  /// How long Open WebUI waits on the form [data], within its own bounds.
  static Duration _elicitationTimeout(Map<String, dynamic> data) {
    final raw = data['timeout_ms'];
    return Duration(
      milliseconds: raw is int && raw >= 60000 && raw <= 240000 ? raw : 120000,
    );
  }

  void answer(String promptIdentity, Map<String, dynamic> answers) {
    final current = state;
    if (current == null ||
        current.reconnecting ||
        current.prompt.identity != promptIdentity) {
      return;
    }
    _settle(<String, dynamic>{'status': 'answered', 'answers': answers});
  }

  void decide(String promptIdentity, bool approved) {
    final current = state;
    if (current == null ||
        current.reconnecting ||
        current.prompt.identity != promptIdentity ||
        current.prompt.kind != OpenWebUiComposerPromptKind.confirmation) {
      return;
    }
    _settle(approved);
  }

  /// Answers the MCP server's request [promptIdentity]: [response] is
  /// `{action: accept|decline|cancel}`, with `content` on a form's accept.
  void respondElicitation(
    String promptIdentity,
    Map<String, dynamic> response,
  ) {
    final current = state;
    if (current == null ||
        current.reconnecting ||
        current.prompt.identity != promptIdentity ||
        current.prompt.kind != OpenWebUiComposerPromptKind.elicitation) {
      return;
    }
    _settle(response);
  }

  /// A request a chat's stream took from the socket, raised in
  /// [conversationId]; [chat] is what became of that chat since. One raised in
  /// a chat the person left waits there ([waitInLeftChat]); one of another
  /// account's is answered as nobody answering it. The server's end of a
  /// request counts whichever chat is open: it names the one form it ends,
  /// which may wait in a chat the person left.
  void takeFromStream({
    required OpenWebUiStreamChat chat,
    required String? conversationId,
    String? answerId,
    required String type,
    required Map<String, dynamic> data,
    required void Function(dynamic response) acknowledge,
    SocketService? socket,
  }) {
    if (type == 'request:interaction:done') {
      handleSocketRequest(
        conversationId: conversationId ?? '',
        type: type,
        data: data,
        acknowledge: acknowledge,
      );
      return;
    }
    final owned = chat == OpenWebUiStreamChat.open;
    final held = state;
    if (!owned &&
        held != null &&
        type == 'request:elicitation' &&
        data['interaction_id'] == _interaction) {
      // The waiting form sent again, through a stream of a chat no longer
      // open: still the form the person left waiting.
      handleSocketRequest(
        conversationId: held.conversationId,
        type: type,
        data: data,
        acknowledge: acknowledge,
        socket: socket,
      );
      return;
    }
    // A form for a chat a form is kept in goes where any form for that chat
    // goes, whichever chat is open (handleSocketRequest decides).
    final kept =
        type == 'request:elicitation' &&
        conversationId != null &&
        _keeps(conversationId);
    if (!kept &&
        chat == OpenWebUiStreamChat.left &&
        waitInLeftChat(
          conversationId: conversationId ?? '',
          type: type,
          data: data,
          acknowledge: acknowledge,
          socket: socket,
          answerId: answerId,
        )) {
      return;
    }
    if (!kept && (!owned || conversationId == null || conversationId.isEmpty)) {
      _safeAcknowledge(acknowledge, switch (type) {
        'confirmation' => false,
        'request:elicitation' => OpenWebUiElicitation.cancelled,
        'input' => _cancelledText,
        _ => const <String, dynamic>{'status': 'cancelled', 'answers': {}},
      });
      return;
    }
    handleSocketRequest(
      conversationId: conversationId,
      type: type,
      data: data,
      acknowledge: acknowledge,
      socket: socket,
      open: owned,
      answerId: answerId,
    );
  }

  /// The person left [conversationId], which answers nothing: what it asks
  /// waits on, shown again when they come back, until it is answered or the
  /// server stops waiting (its deadline, or its connection gone). Its text
  /// questions are cancelled: they are dialogs, and would stand over another
  /// chat.
  void leftConversation(String? conversationId) =>
      _cancelTextQuestions(conversationId);

  /// The page that shows prompts went away (the person opened a folder, a
  /// note or a channel in its place): as when they leave its chat.
  void pageClosed() => _cancelTextQuestions();

  Future<void> _askText(
    String conversationId,
    Map<String, dynamic> data,
    void Function(dynamic response) acknowledge,
    SocketService? socket, {
    DateTime? expiresAt,
    String? answerId,
  }) async {
    final question = _TextQuestion(
      conversationId,
      openWebUiInteractionKey(
        data,
        'input:${clock.now().microsecondsSinceEpoch}:${_textQuestions.length}',
      ),
      acknowledge,
      expiresAt ?? clock.now().add(_textTimeout),
      answerId,
    );
    _textQuestions.add(question);
    _tellTextQuestions();
    final unwatch = socket?.onInteractionDone(
      question.interaction,
      (why) => _textEnded(question, why),
    );
    // Set before the host is asked, and so ahead of a limit of its own.
    final wait =
        expiresAt?.difference(clock.now()) ??
        ref.read(openWebUiTextQuestionLimitProvider);
    final timeout = wait == null
        ? null
        : Timer(wait, () {
            _noteRanOut(question.chat, question.answerId);
            _cancelTextQuestion(question);
          });
    String? answer;
    try {
      answer = await askOpenWebUiInput(
        ref.read(uiRequestPortProvider),
        data,
        chatId: conversationId,
        until: question.ended,
      );
    } finally {
      timeout?.cancel();
      unwatch?.call();
      _textQuestions.remove(question);
      _tellTextQuestions();
    }
    if (question.waits) _safeAcknowledge(acknowledge, answer ?? _cancelledText);
  }

  void _tellTextQuestions() {
    if (!ref.mounted) return;
    ref.read(openWebUiTextQuestionChatIdsProvider.notifier)._put(<String>{
      for (final question in _textQuestions) question.chat,
    });
  }

  /// Answers the text questions asked in [conversationId], or all of them, as
  /// nobody answering, and takes them away.
  void _cancelTextQuestions([String? conversationId]) {
    for (final question in [..._textQuestions]) {
      if (conversationId != null && question.chat != conversationId) continue;
      _cancelTextQuestion(question);
    }
  }

  void _textEnded(_TextQuestion question, SocketInteractionEnd why) {
    if (question.waits && _ranOutBy(why, question.expiresAt)) {
      _noteRanOut(question.chat, question.answerId);
    }
    question.end();
  }

  void _cancelTextQuestion(_TextQuestion question) {
    if (question.waits) _safeAcknowledge(question.acknowledge, _cancelledText);
    question.end();
  }

  void cancel() {
    if (state == null && _acknowledge == null) return;
    _settle(_cancelledAnswer(state?.prompt.kind));
  }

  /// The time of what is held is up.
  void _timedOut() {
    if (state case final held?) _noteRanOut(held.conversationId, _heldAnswerId);
    cancel();
  }

  void _noteRanOut(String chatId, String? answerId) {
    if (!ref.mounted) return;
    if (answerId == null) {
      // A server's own form belongs to no answer.
      DebugLogger.log('ran-out-question-of-no-answer', scope: 'chat/prompts');
      return;
    }
    unawaited(
      ref
          .read(openWebUiRanOutQuestionsProvider.notifier)
          .note(chatId, answerId),
    );
  }

  /// Open WebUI's timer starts before ours, and its end of a request names no
  /// reason: one this close to the deadline is taken for the deadline, an
  /// earlier one for an answer given elsewhere.
  static const Duration _serverLead = Duration(seconds: 5);

  static bool _ranOutBy(SocketInteractionEnd why, DateTime expiresAt) =>
      why == SocketInteractionEnd.server &&
      !clock.now().isBefore(expiresAt.subtract(_serverLead));

  /// Whether a form waits in [chatId] that can be answered now (not waiting
  /// to be sent again).
  bool holdsAnswerableForm(String chatId) {
    final held = state;
    return held != null &&
        held.conversationId == chatId &&
        held.prompt.kind == OpenWebUiComposerPromptKind.elicitation &&
        !held.reconnecting;
  }

  /// Whether the live prompt is a form for [chatId], answerable or waiting
  /// to be sent again.
  bool holdsFormIn(String chatId) {
    final held = state;
    return held != null &&
        held.conversationId == chatId &&
        held.prompt.kind == OpenWebUiComposerPromptKind.elicitation;
  }

  /// Whether a form is kept in [chatId] ([OpenWebUiWaitingForms]): one Open
  /// WebUI may send again, by whichever route.
  bool _keeps(String chatId) =>
      _waitingForms()?.deadlineFor(chatId) != null;

  /// A form for a chat a form is kept in, while another chat's prompt holds
  /// the one live place: it waits behind it ([OpenWebUiWaitingForms.park])
  /// rather than replacing it, whether it came through the socket alone or
  /// through a stream of a chat not open. Every route to the live place
  /// passes here. (Through the open chat's own answer it takes the place,
  /// and a kept form there steps aside: [_stepAsideFor].)
  bool _waitBehind(
    String conversationId,
    Map<String, dynamic> data,
    void Function(dynamic response) acknowledge,
    SocketService? socket,
  ) {
    final held = state;
    if (held == null ||
        held.conversationId == conversationId ||
        !_keeps(conversationId) ||
        _onlyThisShown(conversationId, held.conversationId)) {
      return false;
    }
    _waitingForms()!.park(conversationId, data, acknowledge, socket);
    return true;
  }

  /// Whether [chatId] is on screen, and [other] is not.
  bool _onlyThisShown(String chatId, String other) {
    final shown = ref.read(shownChatsProvider).values;
    return shown.contains(chatId) && !shown.contains(other);
  }

  /// The person opened [chatId]: what waits there takes the one live place.
  /// Another chat's prompt that holds it waits aside; one that can't (a form
  /// of a temporary chat, which is not opened again) ends. With nothing
  /// waiting, the place changes hands once something is asked there.
  void _opened(String? chatId) {
    if (chatId == null) return;
    for (final text in [..._leftTexts]) {
      if (text.chat != chatId) continue;
      final late = !text.expiresAt.isAfter(clock.now());
      _letTextGo(text, answer: late, ranOut: late);
      if (late) continue;
      unawaited(
        _askText(
          chatId,
          text.data,
          text.acknowledge,
          text.socket,
          expiresAt: text.expiresAt,
          answerId: text.answerId,
        ),
      );
    }
    if (state?.conversationId == chatId) return;
    if (!_left.containsKey(chatId) &&
        !(_waitingForms()?.isParked(chatId) ?? false)) {
      return;
    }
    if (state != null && !_stepAsideFor(chatId) && !_leaveWaiting(chatId)) {
      cancel();
    }
    final left = _left.remove(chatId)?..end();
    if (left == null) {
      _waitingForms()?.offerWaiting(chatId);
      return;
    }
    final shown = left.shown;
    _acknowledge = left.acknowledge;
    _pendingKind = shown.prompt.kind;
    _heldSocket = left.socket;
    _heldUserId = _signedInUserId();
    // Its chat may have got another id meanwhile.
    state = shown._in(chatId);
    _heldAnswerId = left.answerId;
    _timeout = Timer(shown.expiresAt.difference(clock.now()), _timedOut);
    _interaction = left.interaction;
    _watchEnd(left.socket);
  }

  /// The question or confirmation held in another chat than [conversationId],
  /// whose prompt takes the one live place, waits aside unanswered: until its
  /// chat is opened, its deadline passes (answered as nobody answering it),
  /// or its server or connection ends it.
  bool _leaveWaiting(String conversationId) {
    final held = state;
    final interaction = _interaction;
    if (held == null ||
        interaction == null ||
        held.conversationId == conversationId ||
        held.prompt.kind == OpenWebUiComposerPromptKind.elicitation ||
        !ref.read(openWebUiFormsRejoinProvider)) {
      return false;
    }
    final chatId = held.conversationId;
    final socket = _heldSocket;
    final answerId = _heldAnswerId;
    final acknowledge = _letGo();
    if (acknowledge == null) return true;
    _putAside(
      chatId,
      _LeftPrompt(held, acknowledge, interaction, socket, answerId),
    );
    return true;
  }

  void _putAside(String chatId, _LeftPrompt left) {
    left.timeout = Timer(
      left.shown.expiresAt.difference(clock.now()),
      () => _letLeftGo(chatId, answer: true, ranOut: true),
    );
    left.stopWatching = left.socket?.onInteractionDone(
      left.interaction,
      (why) => scheduleMicrotask(() {
        if (ref.mounted && identical(_left[chatId], left)) {
          _letLeftGo(
            chatId,
            answer: false,
            ranOut: _ranOutBy(why, left.shown.expiresAt),
          );
        }
      }),
    );
    _left[chatId] = left;
    scheduleMicrotask(_tellQuestionChats);
  }

  void _letLeftGo(String chatId, {required bool answer, bool ranOut = false}) {
    final left = _left.remove(chatId);
    if (left == null) return;
    left.end();
    if (ranOut) _noteRanOut(chatId, left.answerId);
    if (answer) {
      _safeAcknowledge(
        left.acknowledge,
        _cancelledAnswer(left.shown.prompt.kind),
      );
    }
    if (ref.mounted) scheduleMicrotask(_tellQuestionChats);
  }

  void _waitWithText(_LeftText text) {
    text.timeout = Timer(
      text.expiresAt.difference(clock.now()),
      () => _letTextGo(text, answer: true, ranOut: true),
    );
    text.stopWatching = text.socket?.onInteractionDone(
      text.interaction,
      (why) => scheduleMicrotask(() {
        if (!ref.mounted) return;
        _letTextGo(text, answer: false, ranOut: _ranOutBy(why, text.expiresAt));
      }),
    );
    _leftTexts.add(text);
    scheduleMicrotask(_tellQuestionChats);
  }

  void _letTextGo(_LeftText text, {required bool answer, bool ranOut = false}) {
    if (!_leftTexts.remove(text)) return;
    text.end();
    if (ranOut) _noteRanOut(text.chat, text.answerId);
    if (answer) _safeAcknowledge(text.acknowledge, _cancelledText);
    if (ref.mounted) scheduleMicrotask(_tellQuestionChats);
  }

  void _tellQuestionChats() {
    if (!ref.mounted) return;
    final held = state;
    ref.read(openWebUiQuestionChatIdsProvider.notifier)._put(<String>{
      ..._left.keys,
      for (final text in _leftTexts) text.chat,
      if (held != null &&
          held.prompt.kind != OpenWebUiComposerPromptKind.elicitation)
        held.conversationId,
    });
  }

  /// A form kept in another chat than [conversationId], whose prompt takes
  /// the one live place: it waits behind it, unanswered, instead of being
  /// cancelled, as Open WebUI still waits on it. Nothing answers it on its
  /// way out, and its chat stays kept and joined.
  bool _stepAsideFor(String conversationId) {
    final held = state;
    if (held == null || !_rejoins || held.conversationId == conversationId) {
      return false;
    }
    final waiting = _waitingForms();
    if (waiting == null) return false;
    final acknowledge = _over ? null : _acknowledge;
    final data = _heldData;
    waiting.letGo(held.conversationId, this);
    // One waiting to be sent again has nothing to wait with: its chat's
    // join brings it back.
    if (!held.reconnecting && acknowledge != null && data != null) {
      waiting.park(held.conversationId, data, acknowledge, _heldSocket);
    }
    _setDown();
    return true;
  }

  /// Another live prompt holds the form kept in [chatId] now
  /// ([OpenWebUiWaitingForms.hold]): nothing of it is left here.
  void handedOver(String chatId) {
    final held = state;
    if (held == null || !_rejoins || held.conversationId != chatId) return;
    final stale = _over ? null : _acknowledge;
    _setDown();
    // Two deliveries of one request: the first is answered as nobody
    // answering, the form keeps the newer.
    if (stale != null) _safeAcknowledge(stale, OpenWebUiElicitation.cancelled);
  }

  /// The form held is not held here any more, and has not ended.
  void _setDown() {
    _rejoins = false;
    _reconnectWait?.cancel();
    _reconnectWait = null;
    _acknowledge = null;
    _pendingKind = null;
    _timeout?.cancel();
    _timeout = null;
    _heldData = null;
    _heldSocket = null;
    _unwatchEnd();
    state = null;
  }

  /// Open WebUI did not send the form in [chatId] again (or refused the
  /// join, or the account changed): it goes, with nothing to answer through.
  void gaveUp(String chatId) {
    final held = state;
    if (held == null || held.conversationId != chatId || !_rejoins) return;
    final id = _interaction;
    if (id != null) _ended(id, SocketInteractionEnd.connection);
  }

  void _hold(
    String conversationId,
    OpenWebUiComposerPrompt prompt,
    void Function(dynamic response) acknowledge,
    Map<String, dynamic> data,
    SocketService? socket,
  ) {
    final form = prompt.kind == OpenWebUiComposerPromptKind.elicitation;
    // A form in a saved chat joins it, so that Open WebUI can send it again
    // after a reconnect (a temporary chat cannot be joined: Open WebUI's
    // `is_saved_chat_id`).
    _rejoins =
        form &&
        !conversationId.startsWith('local:') &&
        !conversationId.startsWith('temporary:');
    final waiting = _rejoins ? _waitingForms() : null;
    // A form sent again after a relaunch keeps the deadline Open WebUI
    // counts from its first send.
    final expiresAt =
        waiting?.deadlineFor(conversationId) ??
        clock.now().add(debugOpenWebUiPromptTimeoutOverride ?? prompt.timeout);
    _acknowledge = acknowledge;
    _pendingKind = prompt.kind;
    _heldData = data;
    _heldSocket = socket;
    _heldUserId = _signedInUserId();
    _keptIn = waiting == null ? null : (waiting, conversationId);
    state = OpenWebUiLivePromptState(
      conversationId: conversationId,
      prompt: prompt,
      expiresAt: expiresAt,
    );
    _timeout = Timer(expiresAt.difference(clock.now()), _timedOut);
    _interaction = openWebUiInteractionKey(data, prompt.identity);
    _watchEnd(socket);
    waiting?.hold(conversationId, expiresAt, this);
  }

  /// Every prompt's answer goes over the socket it came over, so it ends
  /// with that socket. A form that joins its chat outlives it: Open WebUI
  /// sends it again over the next connection ([_connectionWent]).
  void _watchEnd(SocketService? socket) {
    final id = _interaction;
    _over = false;
    if (socket == null || id == null) return;
    // A socket being replaced ends it from inside the build that replaces
    // it, where no other provider may change: it goes just after.
    _stopWatchingEnd = socket.onInteractionDone(
      id,
      (why) {
        _over = true;
        scheduleMicrotask(() {
          if (!ref.mounted) return;
          if (why == SocketInteractionEnd.server) {
            _ended(id, why);
          } else {
            _connectionWent(id);
          }
        });
      },
    );
  }

  /// The connection the prompt [interactionId] came over went: its answer
  /// can reach nothing. A form that joins its chat, for the same person,
  /// waits to be sent again over the next connection; anything else ends.
  void _connectionWent(String interactionId) {
    final held = state;
    if (held == null || _interaction != interactionId) return;
    if (!_rejoins || _signedInUserId() != _heldUserId) {
      _ended(interactionId, SocketInteractionEnd.connection);
      return;
    }
    _acknowledge = null;
    _stopWatchingEnd = null;
    state = held._reconnecting(true);
    _reconnectWait?.cancel();
    _reconnectWait = Timer(kOpenWebUiFormReconnectWait, () {
      if (ref.mounted) gaveUp(held.conversationId);
    });
  }

  /// The form held, sent again: answered over the connection it came over
  /// now, and as it was (what was typed stays).
  void _resent(
    void Function(dynamic response) acknowledge,
    SocketService? socket,
  ) {
    final held = state!;
    _reconnectWait?.cancel();
    _reconnectWait = null;
    _stopWatchingEnd?.call();
    _stopWatchingEnd = null;
    final stale = _acknowledge;
    _acknowledge = acknowledge;
    // Two deliveries of one request: the first is answered as nobody
    // answering, the form keeps the newer.
    if (stale != null && !identical(stale, acknowledge)) {
      _safeAcknowledge(stale, OpenWebUiElicitation.cancelled);
    }
    _heldSocket = socket;
    _watchEnd(socket);
    if (held.reconnecting) state = held._reconnecting(false);
    if (_rejoins) _waitingForms()?.formArrived(held.conversationId);
  }

  OpenWebUiWaitingForms? _waitingForms() {
    try {
      return ref.read(openWebUiWaitingFormsProvider.notifier);
    } on Object {
      return null;
    }
  }

  String? _signedInUserId() {
    try {
      return ref.read(currentUserProvider2)?.id;
    } on Object {
      return null;
    }
  }

  /// The form held is over for good: its chat is let go.
  void _forgetHeld() {
    final held = state;
    if (held == null || !_rejoins) return;
    _rejoins = false;
    _waitingForms()?.ended(held.conversationId, this);
  }

  /// The server stopped waiting on the request [interactionId] (answered,
  /// timed out, or its connection went): it goes without an answer, which
  /// nobody would read.
  void _ended(String interactionId, SocketInteractionEnd why) {
    for (final MapEntry(key: chat, value: left) in [..._left.entries]) {
      if (left.interaction != interactionId) continue;
      final ranOut = _ranOutBy(why, left.shown.expiresAt);
      _letLeftGo(chat, answer: false, ranOut: ranOut);
    }
    for (final text in [..._leftTexts]) {
      if (text.interaction != interactionId) continue;
      final ranOut = _ranOutBy(why, text.expiresAt);
      _letTextGo(text, answer: false, ranOut: ranOut);
    }
    final held = state;
    if (held == null || _interaction != interactionId) return;
    if (_ranOutBy(why, held.expiresAt)) {
      _noteRanOut(held.conversationId, _heldAnswerId);
    }
    _letGo();
  }

  void _unwatchEnd() {
    final stop = _stopWatchingEnd;
    _stopWatchingEnd = null;
    _interaction = null;
    stop?.call();
  }

  void _settle(dynamic response) {
    final acknowledge = _letGo();
    if (acknowledge != null) _safeAcknowledge(acknowledge, response);
  }

  /// Nothing is held any more; what would have answered it.
  void Function(dynamic response)? _letGo() {
    _forgetHeld();
    _reconnectWait?.cancel();
    _reconnectWait = null;
    _unwatchEnd();
    final acknowledge = _acknowledge;
    _acknowledge = null;
    _pendingKind = null;
    _timeout?.cancel();
    _timeout = null;
    _heldData = null;
    _heldSocket = null;
    _heldAnswerId = null;
    state = null;
    return acknowledge;
  }

  /// This goes with a form held that is kept: nothing answers it. A window's
  /// chat that closed leaves it to the app's own; with the app itself gone,
  /// Open WebUI sends it again after a relaunch.
  void _leaveForm() {
    final kept = _keptIn;
    final data = _heldData;
    if (kept == null || data == null || !_rejoins) return;
    final (forms, chatId) = kept;
    final acknowledge = _over ? null : _acknowledge;
    _acknowledge = null;
    forms.leftBy(this, chatId, data, acknowledge, _heldSocket);
  }

  void _respondToAbandonedPrompt() {
    final acknowledge = _acknowledge;
    if (acknowledge == null) return;
    _acknowledge = null;
    final response = _cancelledAnswer(_pendingKind);
    _pendingKind = null;
    _safeAcknowledge(acknowledge, response);
  }

  /// What a text question is answered when nobody answers it, as Open WebUI's
  /// own page answers for Cancel.
  static const Object _cancelledText = false;

  /// What a prompt of [kind] is answered when nobody answers it.
  static Object _cancelledAnswer(OpenWebUiComposerPromptKind? kind) =>
      switch (kind) {
        OpenWebUiComposerPromptKind.confirmation => false,
        OpenWebUiComposerPromptKind.elicitation =>
          OpenWebUiElicitation.cancelled,
        _ => const <String, dynamic>{'status': 'cancelled', 'answers': {}},
      };

  void _safeAcknowledge(
    void Function(dynamic response) acknowledge,
    dynamic response,
  ) {
    try {
      acknowledge(response);
    } catch (_) {}
  }
}

/// What waits in a chat the person left, over the [socket] it is answered on.
abstract base class _Left {
  _Left(this.acknowledge, this.interaction, this.socket, this.answerId);

  final void Function(dynamic response) acknowledge;
  final String interaction;
  final SocketService? socket;

  /// The answer that asked, when it is known.
  final String? answerId;
  Timer? timeout;
  void Function()? stopWatching;

  void end() {
    timeout?.cancel();
    stopWatching?.call();
  }
}

/// A question or confirmation, as it is held once [shown].
final class _LeftPrompt extends _Left {
  _LeftPrompt(
    this.shown,
    super.acknowledge,
    super.interaction,
    super.socket,
    super.answerId,
  );

  final OpenWebUiLivePromptState shown;
}

/// A text question, asked with [data] in its dialog once [chat] is opened.
final class _LeftText extends _Left {
  _LeftText(
    this.chat,
    this.data,
    super.acknowledge,
    super.interaction,
    super.socket,
    this.expiresAt,
    super.answerId,
  );

  /// It can get another id in place.
  String chat;
  final Map<String, dynamic> data;
  final DateTime expiresAt;
}

/// A text question the host is asking for [chat], while the server [waits].
final class _TextQuestion {
  _TextQuestion(
    this.chat,
    this.interaction,
    this.acknowledge,
    this.expiresAt,
    this.answerId,
  );

  /// It can get another id in place.
  String chat;
  final String interaction;
  final void Function(dynamic response) acknowledge;

  /// When the server stops waiting.
  final DateTime expiresAt;

  /// The answer that asked, when it is known.
  final String? answerId;
  final Completer<void> _ended = Completer<void>();

  Future<void> get ended => _ended.future;
  bool get waits => !_ended.isCompleted;

  void end() {
    if (waits) _ended.complete();
  }
}
