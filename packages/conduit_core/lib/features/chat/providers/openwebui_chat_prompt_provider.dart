import 'dart:async';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';
import 'package:meta/meta.dart';

import 'package:conduit_core/models/openwebui_chat_prompt.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit_core/services/socket_service.dart';

@visibleForTesting
Duration? debugOpenWebUiPromptTimeoutOverride;

@immutable
class OpenWebUiLivePromptState {
  const OpenWebUiLivePromptState({
    required this.conversationId,
    required this.prompt,
    required this.expiresAt,
  });

  final String conversationId;
  final OpenWebUiComposerPrompt prompt;

  /// When the server stops waiting, fixed when the prompt arrived: the same
  /// on every offer of it, however late the person comes back.
  final DateTime expiresAt;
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

  @override
  OpenWebUiLivePromptState? build() {
    ref.onDispose(() {
      _timeout?.cancel();
      _unwatchEnd();
      _respondToAbandonedPrompt();
    });
    return null;
  }

  void handleSocketRequest({
    required String conversationId,
    required String type,
    required Map<String, dynamic> data,
    required void Function(dynamic response) acknowledge,
    SocketService? socket,
  }) {
    if (type == 'request:interaction:done') {
      final id = data['interaction_id'];
      if (id is String) _ended(id);
      return;
    }
    cancel();
    if (type == 'request:elicitation') {
      final elicitation = parseOpenWebUiElicitation(data);
      if (elicitation == null) {
        _safeAcknowledge(acknowledge, OpenWebUiElicitation.cancelled);
        return;
      }
      final rawTimeout = data['timeout_ms'];
      final prompt = OpenWebUiComposerPrompt(
        identity: 'live:${DateTime.now().microsecondsSinceEpoch}',
        kind: OpenWebUiComposerPromptKind.elicitation,
        title: elicitation.serverName,
        message: elicitation.message,
        elicitation: elicitation,
        // Open WebUI's own bounds on how long it waits.
        timeout: Duration(
          milliseconds:
              rawTimeout is int && rawTimeout >= 60000 && rawTimeout <= 240000
              ? rawTimeout
              : 120000,
        ),
      );
      _hold(conversationId, prompt, acknowledge, data, socket);
      return;
    }
    if (type == 'request:user_input') {
      final prompt = parseOpenWebUiAskUserPrompt(
        data,
        identity: 'live:${DateTime.now().microsecondsSinceEpoch}',
      );
      if (prompt == null) {
        _safeAcknowledge(acknowledge, const <String, dynamic>{
          'error': 'Invalid user input request.',
        });
        return;
      }
      _hold(conversationId, prompt, acknowledge, data, socket);
      return;
    }

    if (type == 'confirmation') {
      final text = openWebUiConfirmationText(data);
      final prompt = OpenWebUiComposerPrompt(
        identity: 'live:${DateTime.now().microsecondsSinceEpoch}',
        kind: OpenWebUiComposerPromptKind.confirmation,
        title: text.title,
        message: text.message,
      );
      _hold(conversationId, prompt, acknowledge, data, socket);
      return;
    }

    _safeAcknowledge(acknowledge, const <String, dynamic>{
      'error': 'Unsupported input request.',
    });
  }

  void answer(String promptIdentity, Map<String, dynamic> answers) {
    final current = state;
    if (current == null || current.prompt.identity != promptIdentity) return;
    _settle(<String, dynamic>{'status': 'answered', 'answers': answers});
  }

  void decide(String promptIdentity, bool approved) {
    final current = state;
    if (current == null ||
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
        current.prompt.identity != promptIdentity ||
        current.prompt.kind != OpenWebUiComposerPromptKind.elicitation) {
      return;
    }
    _settle(response);
  }

  /// A request a chat's stream took from the socket, raised in
  /// [conversationId]; [owned] is whether that chat is still the one open.
  /// One raised in a chat no longer open is answered as nobody answering
  /// it. The server's end of a request counts whichever chat is open: it
  /// names the one form it ends, which may wait in a chat the person left.
  void takeFromStream({
    required bool owned,
    required String? conversationId,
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
    if (!owned || conversationId == null || conversationId.isEmpty) {
      _safeAcknowledge(acknowledge, switch (type) {
        'confirmation' => false,
        'request:elicitation' => OpenWebUiElicitation.cancelled,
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
    );
  }

  /// The person left [conversationId]. Its question or confirmation is
  /// cancelled. An MCP server's form waits on, shown again when they come
  /// back, until it is answered or the server stops waiting (its deadline,
  /// or its connection gone).
  void leftConversation(String? conversationId) {
    final current = state;
    if (conversationId == null ||
        current?.conversationId != conversationId ||
        current?.prompt.kind == OpenWebUiComposerPromptKind.elicitation) {
      return;
    }
    cancel();
  }

  /// The page that shows prompts went away (the person opened a folder, a
  /// note or a channel in its place). A question or confirmation is
  /// cancelled; an MCP server's form waits on, as when they leave its chat.
  void pageClosed() {
    if (state?.prompt.kind == OpenWebUiComposerPromptKind.elicitation) return;
    cancel();
  }

  void cancel() {
    if (state == null && _acknowledge == null) return;
    _settle(_cancelledAnswer(state?.prompt.kind));
  }

  void _hold(
    String conversationId,
    OpenWebUiComposerPrompt prompt,
    void Function(dynamic response) acknowledge,
    Map<String, dynamic> data,
    SocketService? socket,
  ) {
    final wait = debugOpenWebUiPromptTimeoutOverride ?? prompt.timeout;
    _acknowledge = acknowledge;
    _pendingKind = prompt.kind;
    state = OpenWebUiLivePromptState(
      conversationId: conversationId,
      prompt: prompt,
      expiresAt: clock.now().add(wait),
    );
    _timeout = Timer(wait, cancel);
    final named = data['interaction_id'];
    final id = named is String ? named : 'conduit:${prompt.identity}';
    _interaction = id;
    if (socket == null) return;
    // A socket being replaced ends it from inside the build that replaces
    // it, where no other provider may change: it goes just after.
    _stopWatchingEnd = socket.onInteractionDone(
      id,
      () => scheduleMicrotask(() {
        if (ref.mounted) _ended(id);
      }),
    );
  }

  /// The server stopped waiting on the request [interactionId] (answered,
  /// timed out, or its connection went): it goes without an answer, which
  /// nobody would read.
  void _ended(String interactionId) {
    if (state == null || _interaction != interactionId) return;
    _acknowledge = null;
    _pendingKind = null;
    _timeout?.cancel();
    _timeout = null;
    _unwatchEnd();
    state = null;
  }

  void _unwatchEnd() {
    final stop = _stopWatchingEnd;
    _stopWatchingEnd = null;
    _interaction = null;
    stop?.call();
  }

  void _settle(dynamic response) {
    _unwatchEnd();
    final acknowledge = _acknowledge;
    _acknowledge = null;
    _pendingKind = null;
    _timeout?.cancel();
    _timeout = null;
    state = null;
    if (acknowledge != null) _safeAcknowledge(acknowledge, response);
  }

  void _respondToAbandonedPrompt() {
    final acknowledge = _acknowledge;
    if (acknowledge == null) return;
    _acknowledge = null;
    final response = _cancelledAnswer(_pendingKind);
    _pendingKind = null;
    _safeAcknowledge(acknowledge, response);
  }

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
