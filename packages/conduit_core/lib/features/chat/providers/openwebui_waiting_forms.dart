import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:riverpod/riverpod.dart';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart'
    show currentUserProvider2;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatSessionRegistryProvider, openChatAwaitsAnswer;
import 'package:conduit_core/features/chat/providers/openwebui_chat_prompt_provider.dart';
import 'package:conduit_core/models/openwebui_elicitation.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:conduit_core/persistence/preferences_store.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show activeServerProvider, socketServiceProvider;
import 'package:conduit_core/services/socket_service.dart';

/// Whether this container's live prompt is the app's own, where what waits in
/// one chat steps aside for another's. A window's chat (a chat scope) overrides
/// this off: it holds its own chat's alone. A form is kept in either.
final openWebUiFormsRejoinProvider = Provider<bool>((ref) => true);

/// Whether what Open WebUI asks in a chat the person has left waits there for
/// them to open it: where the app shows its chats on a page of its own. A
/// host of windows overrides this off, as its chats' scopes hold their own.
final openWebUiLeftQuestionsProvider = Provider<bool>((ref) => true);

/// How long this host leaves a text question standing before it ends it with
/// no answer, as if the person had; null where it stands until the server or
/// the person ends it.
final openWebUiTextQuestionLimitProvider = Provider<Duration?>((ref) => null);

/// How long after a join is answered Open WebUI has to send a waiting form
/// again: it looks for a joined session each second, so silence means it has
/// stopped waiting.
const Duration kOpenWebUiFormResendWait = Duration(seconds: 5);

/// The chats an MCP server's form waits in, by when
/// Open WebUI stops waiting. Kept across a relaunch (the chat's id and that
/// time only, nothing from the form) until the time passes or the account
/// changes, and joined on the socket while kept: the chat list marks them as
/// waiting.
final openWebUiWaitingFormsProvider =
    NotifierProvider<OpenWebUiWaitingForms, Map<String, DateTime>>(
      OpenWebUiWaitingForms.new,
    );

class OpenWebUiWaitingForms extends Notifier<Map<String, DateTime>> {
  SocketService? _socket;

  /// [state] as last written, for what a listener here runs: reading [state]
  /// there would bring the socket on, which follows the user too, and close
  /// the one a form is still to be cancelled over.
  Map<String, DateTime> _kept = const <String, DateTime>{};
  final Map<String, Timer> _resendWaits = <String, Timer>{};

  /// The minute Open WebUI waits for a joined session after a connection
  /// goes, for kept chats whose form no live prompt holds (restored after a
  /// relaunch, which counts as the drop, or waiting behind another chat's
  /// prompt): from the first drop seen, kept through later ones, until the
  /// form arrives or the chat is let go. A held form keeps its own
  /// ([kOpenWebUiFormReconnectWait] in the live prompt).
  final Map<String, Timer> _recoveryLimits = <String, Timer>{};
  Timer? _prune;

  /// Forms Open WebUI waits on in kept chats while another chat's prompt
  /// holds the one live place ([park]), by chat.
  final Map<String, _Parked> _parked = <String, _Parked>{};

  /// Who holds each kept form, answerable or to be sent again: the app's own
  /// live prompt, or that of one window's chat. With none it waits here. Only
  /// the holder's time, answer and end count, and a new one takes the form
  /// over whole ([hold]).
  final Map<String, OpenWebUiLivePromptNotifier> _holders =
      <String, OpenWebUiLivePromptNotifier>{};

  @override
  Map<String, DateTime> build() {
    ref.onDispose(() {
      _unbind(lost: false);
      _prune?.cancel();
      for (final limit in _recoveryLimits.values) {
        limit.cancel();
      }
      // Unanswered: Open WebUI sends them again after a relaunch.
      for (final chat in _parked.keys.toList()) {
        _letParkedGo(chat, answer: false);
      }
    });
    // Another person or server: what waited was theirs. A first sign-in
    // after a launch is not a change.
    void accountChanged(Object? previous, Object? next) {
      if (previous != null && previous != next) _forgetAll();
    }

    ref.listen<String?>(
      currentUserProvider2.select((user) => user?.id),
      accountChanged,
    );
    // The last server resolved, through a reload: removing another account
    // reads the servers again without changing the active one.
    ref.listen<String?>(
      activeServerProvider.select((server) => server.value?.id),
      accountChanged,
    );
    final kept = _kept = _read();
    ref.listen<SocketService?>(
      socketServiceProvider,
      (_, next) => _bind(next, _kept.keys),
    );
    _bind(ref.read(socketServiceProvider), kept.keys);
    // The app went away with these forms waiting: that was their drop.
    for (final chat in kept.keys) {
      _startRecoveryLimit(chat);
    }
    _schedulePrune(kept);
    return kept;
  }

  /// When Open WebUI stops waiting on the form in [chatId], if one is kept.
  DateTime? deadlineFor(String chatId) {
    final deadline = _kept[chatId];
    return deadline != null && deadline.isAfter(clock.now()) ? deadline : null;
  }

  /// Whether [chatId] is kept but its deadline has passed (its timer not
  /// run yet): Open WebUI has stopped waiting on its form.
  bool expired(String chatId) =>
      state.containsKey(chatId) && deadlineFor(chatId) == null;

  /// A form waits in [chatId] until [deadline]: kept, and the chat joined.
  void remember(String chatId, DateTime deadline) {
    if (!deadline.isAfter(clock.now())) return;
    _write({...state, chatId: deadline});
    _socket?.joinChat(chatId);
  }

  /// [by] holds the form that waits in [chatId] until [deadline]. Whoever held
  /// it before, a live prompt or this, has no part in it any more.
  void hold(String chatId, DateTime deadline, OpenWebUiLivePromptNotifier by) {
    final before = _holders[chatId];
    _holders[chatId] = by;
    if (before != null && !identical(before, by)) before.handedOver(chatId);
    // An earlier delivery that waited here: the form keeps the newer.
    _letParkedGo(chatId, answer: true);
    remember(chatId, deadline);
    formArrived(chatId);
  }

  /// [by] holds the form in [chatId] no more, and it hasn't ended.
  void letGo(String chatId, OpenWebUiLivePromptNotifier by) {
    if (identical(_holders[chatId], by)) _holders.remove(chatId);
  }

  /// The form [by] held in [chatId] ended. Said by another than its holder, it
  /// means nothing.
  void ended(String chatId, OpenWebUiLivePromptNotifier by) {
    if (identical(_holders[chatId], by)) forget(chatId);
  }

  /// The form for [chatId] Open WebUI waits on (sent with [data], answered
  /// through [acknowledge], over [socket]) while another chat's prompt holds
  /// the one live place. It waits here unanswered, its chat still kept,
  /// marked and joined, until that place is free ([offerWaiting]), its
  /// deadline passes (answered `cancel`), Open WebUI stops waiting, or its
  /// connection goes (then its chat's next join brings it back).
  void park(
    String chatId,
    Map<String, dynamic> data,
    void Function(dynamic response) acknowledge,
    SocketService? socket,
  ) {
    // Past its deadline (its timer not run yet): Open WebUI has stopped
    // waiting, and it is answered as an expired form is.
    if (deadlineFor(chatId) == null) {
      _cancelSafely(acknowledge);
      return;
    }
    formArrived(chatId);
    final earlier = _parked[chatId];
    if (earlier != null && !identical(earlier.acknowledge, acknowledge)) {
      // Two deliveries of one request: the form keeps the newer.
      _letParkedGo(chatId, answer: true);
    }
    // A form a stream brought without naming its socket came over the app's.
    final over = socket ?? _socket;
    final parked = _Parked(data, acknowledge, over);
    // Known on the socket as a held form is: by Open WebUI's id, or a key
    // of our own, so its connection going ends it either way.
    if (over != null) {
      parked.stopWatching = over.onInteractionDone(
        openWebUiInteractionKey(
          data,
          'parked:$chatId:${clock.now().microsecondsSinceEpoch}',
        ),
        (why) {
          parked.over = true;
          scheduleMicrotask(() {
            if (!ref.mounted || !identical(_parked[chatId], parked)) return;
            _letParkedGo(chatId, answer: false);
            if (why == SocketInteractionEnd.server) return forget(chatId);
            _startRecoveryLimit(chatId);
          });
        },
      );
    }
    _parked[chatId] = parked;
  }

  void _letParkedGo(String chatId, {required bool answer}) {
    final parked = _parked.remove(chatId);
    if (parked == null) return;
    parked.stopWatching?.call();
    if (answer) _cancelSafely(parked.acknowledge);
  }

  static void _cancelSafely(void Function(dynamic response) acknowledge) {
    try {
      acknowledge(OpenWebUiElicitation.cancelled);
    } catch (_) {}
  }

  /// Whether a form waits in [chatId] behind another chat's prompt.
  bool isParked(String chatId) => _parked.containsKey(chatId);

  /// The live place is free: the form that waited behind the prompt that
  /// held it takes it, [opened]'s or the one with the nearest deadline; the
  /// rest wait on.
  void offerWaiting([String? opened]) {
    if (!ref.mounted || _parked.isEmpty) return;
    final live = _live();
    if (live == null || ref.read(openWebUiLivePromptProvider) != null) return;
    // One whose deadline passed while it waited (its timer not run yet) is
    // answered as an expired form is, and let go; the next is offered.
    for (final chat in _parked.keys.toList()) {
      if (deadlineFor(chat) == null) forget(chat);
    }
    // One whose connection went a moment ago has nothing to be answered by.
    final waiting = [
      for (final MapEntry(key: chat, value: parked) in _parked.entries)
        if (!parked.over) chat,
    ];
    if (waiting.isEmpty) return;
    final far = DateTime.utc(9999);
    final chat = waiting.contains(opened)
        ? opened!
        : waiting.reduce(
            (a, b) => (state[b] ?? far).isBefore(state[a] ?? far) ? b : a,
          );
    final parked = _parked.remove(chat)!;
    parked.stopWatching?.call();
    live.handleSocketRequest(
      conversationId: chat,
      type: 'request:elicitation',
      data: parked.data,
      acknowledge: parked.acknowledge,
      socket: parked.socket,
    );
  }

  /// The form in [chatId] ended: forgotten, and the chat left.
  void forget(String chatId) {
    _holders.remove(chatId);
    _letParkedGo(chatId, answer: true);
    _resendWaits.remove(chatId)?.cancel();
    _recoveryLimits.remove(chatId)?.cancel();
    _socket?.leaveChat(chatId);
    if (!_kept.containsKey(chatId)) return;
    _write({..._kept}..remove(chatId));
  }

  /// The window's chat whose live prompt [by] held the form [data] for [chatId]
  /// closed: it waits here from now on, its connection followed, for the app's
  /// own live prompt ([OpenWebUiLivePromptNotifier.placeWantedFor]). Called as [by] goes, when no
  /// provider may change yet.
  void leftBy(
    OpenWebUiLivePromptNotifier by,
    String chatId,
    Map<String, dynamic> data,
    void Function(dynamic response)? acknowledge,
    SocketService? socket,
  ) {
    if (!ref.mounted || !identical(_holders[chatId], by)) return;
    _holders.remove(chatId);
    if (!_kept.containsKey(chatId)) return;
    // Its connection had gone: the chat's join brings it back.
    if (acknowledge == null) return _startRecoveryLimit(chatId);
    park(chatId, data, acknowledge, socket);
    scheduleMicrotask(() {
      if (ref.mounted) _live()?.placeWantedFor(chatId);
    });
  }

  /// A form for [chatId] arrived (or arrived again): nothing waits for it
  /// any more.
  void formArrived(String chatId) {
    _resendWaits.remove(chatId)?.cancel();
    _recoveryLimits.remove(chatId)?.cancel();
  }

  void _startRecoveryLimit(String chatId) {
    if (_recoveryLimits.containsKey(chatId)) return;
    _recoveryLimits[chatId] = Timer(kOpenWebUiFormReconnectWait, () {
      _recoveryLimits.remove(chatId);
      if (!ref.mounted || (_live(chatId)?.holdsFormIn(chatId) ?? false)) return;
      _gaveUp(chatId);
    });
  }

  void _bind(SocketService? socket, Iterable<String> chats) {
    if (identical(socket, _socket)) return;
    _unbind();
    _socket = socket;
    if (socket == null) return;
    socket
      ..chatJoinedHandler = _joined
      ..chatJoinsLostHandler = _connectionLost
      ..unownedFormHandler = _unownedForm;
    for (final chat in chats) {
      socket.joinChat(chat);
    }
  }

  void _unbind({bool lost = true}) {
    final socket = _socket;
    _socket = null;
    if (socket == null) return;
    if (lost) {
      _connectionLost();
    } else {
      _joinsLost();
    }
    if (socket.chatJoinedHandler == _joined) socket.chatJoinedHandler = null;
    if (socket.chatJoinsLostHandler == _connectionLost) {
      socket.chatJoinsLostHandler = null;
    }
    if (socket.unownedFormHandler == _unownedForm) {
      socket.unownedFormHandler = null;
    }
  }

  void _joined(String chatId, bool joined) {
    if (!ref.mounted || !state.containsKey(chatId)) return;
    if (!joined) {
      // Open WebUI refused it (no access any more, or not a saved chat):
      // nothing will be sent again.
      _gaveUp(chatId);
      return;
    }
    _resendWaits.remove(chatId)?.cancel();
    if (_parked.containsKey(chatId) ||
        (_live(chatId)?.holdsAnswerableForm(chatId) ?? false)) {
      return;
    }
    _resendWaits[chatId] = Timer(kOpenWebUiFormResendWait, () {
      _resendWaits.remove(chatId);
      if (ref.mounted) _gaveUp(chatId);
    });
  }

  /// The connection went: what waited on a join starts over with the next
  /// one's join, and each kept chat's minute starts if it has not (the
  /// form's own deadline still holds).
  void _connectionLost() {
    _joinsLost();
    for (final chat in _kept.keys) {
      _startRecoveryLimit(chat);
    }
  }

  void _joinsLost() {
    for (final wait in _resendWaits.values) {
      wait.cancel();
    }
    _resendWaits.clear();
  }

  bool _unownedForm(Map<String, dynamic> event, void Function(dynamic) ack) {
    final chatId = event['chat_id'];
    final data = event['data'];
    final socket = _socket;
    if (!ref.mounted ||
        chatId is! String ||
        data is! Map ||
        data['data'] is! Map) {
      return false;
    }
    final type = data['type'] as String;
    final asked = Map<String, dynamic>.from(data['data'] as Map);
    final answerId = switch (event['message_id']) {
      final String id when id.isNotEmpty => id,
      _ => null,
    };
    // Only a form is kept for a chat the person has left.
    final kept = type == 'request:elicitation' && deadlineFor(chatId) != null;
    final shown = kept ? null : _showing(chatId, event['message_id']);
    final live = kept
        ? _live(chatId)
        : shown?.read(openWebUiLivePromptProvider.notifier);
    if (live == null) {
      return _live()?.waitInLeftChat(
            conversationId: chatId,
            type: type,
            data: asked,
            acknowledge: ack,
            socket: socket,
            answerId: answerId,
          ) ??
          false;
    }
    // Held, or waiting behind another chat's prompt: the live prompt decides.
    live.handleSocketRequest(
      conversationId: chatId,
      type: type,
      data: asked,
      acknowledge: ack,
      socket: socket,
      open: !kept,
      answerId: answerId,
    );
    return true;
  }

  /// The app's page, or a chat's own window, that has [chatId] open while its
  /// answer [answerId] has a request out in the outbox. The answer of the first
  /// of two waiting messages is fetched, with no stream here to take what its
  /// tools ask.
  ProviderContainer? _showing(String chatId, Object? answerId) {
    for (final container in [
      ref.container,
      for (final scope in ref.read(chatSessionRegistryProvider).scopes)
        if (scope.isShown) scope.container,
    ]) {
      if (openChatAwaitsAnswer(container, chatId, answerId)) {
        return container;
      }
    }
    return null;
  }

  /// Nothing came back for [chatId]: its form ends, and it is forgotten.
  void _gaveUp(String chatId) {
    _live(chatId)?.gaveUp(chatId);
    forget(chatId);
  }

  /// The live prompt [chatId]'s form goes to: its holder. One nobody holds goes
  /// to the window's chat that has that chat open, unless it waits here for the
  /// app's own; else to the app's own.
  OpenWebUiLivePromptNotifier? _live([String? chatId]) {
    if (_holders[chatId] case final holder?) return holder;
    try {
      if (chatId != null && !_parked.containsKey(chatId)) {
        for (final scope in ref.read(chatSessionRegistryProvider).scopes) {
          if (scope.conversation?.id != chatId) continue;
          return scope.container.read(openWebUiLivePromptProvider.notifier);
        }
      }
      return ref.read(openWebUiLivePromptProvider.notifier);
    } on Object {
      return null;
    }
  }

  void _forgetAll() {
    for (final chat in _kept.keys.toList()) {
      _live(chat)?.gaveUp(chat);
      forget(chat);
    }
  }

  Map<String, DateTime> _read() {
    final raw = PreferencesStore.getString(
      PreferenceKeys.openWebUiWaitingForms,
    );
    if (raw == null) return const <String, DateTime>{};
    final now = clock.now();
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return const <String, DateTime>{};
      return <String, DateTime>{
        for (final entry in decoded.entries)
          if (entry.key is String && entry.value is int)
            if (DateTime.fromMillisecondsSinceEpoch(entry.value as int)
                case final deadline when deadline.isAfter(now))
              entry.key as String: deadline,
      };
    } on FormatException {
      return const <String, DateTime>{};
    }
  }

  void _write(Map<String, DateTime> next) {
    state = _kept = Map<String, DateTime>.unmodifiable(next);
    _schedulePrune(next);
    // Best effort: a write refused while signing out loses nothing, as the
    // account's records are cleared then anyway.
    unawaited(
      PreferencesStore.put(
        PreferenceKeys.openWebUiWaitingForms,
        next.isEmpty
            ? null
            : jsonEncode(<String, int>{
                for (final entry in next.entries)
                  entry.key: entry.value.millisecondsSinceEpoch,
              }),
      ).catchError((Object _) {}),
    );
  }

  /// A chat is let go once its time passes, whatever else happens.
  void _schedulePrune(Map<String, DateTime> kept) {
    _prune?.cancel();
    if (kept.isEmpty) return;
    final next = kept.values.reduce((a, b) => a.isBefore(b) ? a : b);
    _prune = Timer(next.difference(clock.now()), () {
      if (!ref.mounted) return;
      final now = clock.now();
      for (final entry in state.entries.toList()) {
        if (!entry.value.isAfter(now)) _gaveUp(entry.key);
      }
      // The timer runs on elapsed time and the check on the device clock:
      // one set back meanwhile releases nothing, so look again.
      _schedulePrune(state);
    });
  }
}

class _Parked {
  _Parked(this.data, this.acknowledge, this.socket);

  final Map<String, dynamic> data;
  final void Function(dynamic response) acknowledge;
  final SocketService? socket;
  void Function()? stopWatching;

  /// Its connection went, or Open WebUI stopped waiting: nothing answers it.
  bool over = false;
}
