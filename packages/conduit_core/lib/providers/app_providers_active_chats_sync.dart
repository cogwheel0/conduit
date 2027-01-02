part of 'app_providers.dart';

/// Helper function to select cached model based on settings and available models.
/// Used by both chat page and defaultModel provider to ensure consistent behavior.
/// Returns a cached model if available, otherwise returns null. Where
/// [desiredModelId] is not among them that is the first one, but for [onlyDesired].
Future<Model?> selectCachedModel(
  OptimizedStorageService storage,
  String? desiredModelId, {
  bool onlyDesired = false,
}) async {
  try {
    final cachedModels = sanitizeRemoteHermesModels(
      sanitizeRemoteDirectModels(await storage.getLocalModels()),
    ).where((model) => !model.isHidden).toList();
    if (cachedModels.isEmpty) return null;

    Model? match;
    if (desiredModelId != null && desiredModelId.isNotEmpty) {
      try {
        match = cachedModels.firstWhere(
          (model) =>
              model.id == desiredModelId ||
              model.name.trim() == desiredModelId.trim(),
        );
      } catch (_) {
        match = null;
      }
    }

    return match ?? (onlyDesired ? null : cachedModels.first);
  } catch (error, stackTrace) {
    DebugLogger.error(
      'cache-select-failed',
      scope: 'models/cache',
      error: error,
      stackTrace: stackTrace,
    );
    return null;
  }
}

// ---------------------------------------------------------------------------
// Active chats tracking (mirrors OpenWebUI Sidebar.svelte activeChatIds)
// ---------------------------------------------------------------------------

/// The chats of [activeChatIdsProvider] with every answer over, where the server
/// still makes a title, tags or follow-ups. That can take long, and the chat
/// lists don't show such a chat as answering.
final onlyTasksChatIdsProvider =
    NotifierProvider<OnlyTasksChatIds, Set<String>>(OnlyTasksChatIds.new);

class OnlyTasksChatIds extends Notifier<Set<String>> {
  @override
  Set<String> build() => const <String>{};

  void _add(String chatId) => state = {...state, chatId};

  void _keep(bool Function(String chatId) stays) {
    if (!state.every(stays)) state = state.where(stays).toSet();
  }
}

/// Tracks the set of chat IDs that have an active background task running.
///
/// Updated via `chat:active` socket events emitted by the backend when a
/// chat processing task starts (`active: true`) or completes (`active: false`).
@Riverpod(keepAlive: true)
class ActiveChatIds extends _$ActiveChatIds {
  @override
  Set<String> build() {
    ref.onDispose(_starts.close);
    ref.onDispose(_idle.close);
    return const <String>{};
  }

  // Monotonic activation tokens so a delayed, conditional clear can detect that
  // a chat was (re)activated after the clear was scheduled and skip itself.
  int _seq = 0;
  final Map<String, int> _activationToken = {};
  final Map<String, int> _changedAt = {};

  /// The marked chats where an answer of this account's ended here. The server
  /// says that nothing runs in a chat only once nobody's answer does, and in a
  /// shared chat it then tells the person whose answer was the last.
  Set<String> get endedHere => Set.unmodifiable(_endedHere);
  final Set<String> _endedHere = {};

  /// An answer of this account's in [chatId] ended here; another may still run,
  /// but in a temporary chat, which is one person's.
  void answerEnded(String chatId) {
    if (state.contains(chatId) && !isTemporaryChat(chatId)) {
      _endedHere.add(chatId);
    }
  }

  /// Every answer in [chatId] is over, unless one began since [token].
  void onlyTasksLeft(String chatId, int? token) {
    if (token == null || _activationToken[chatId] != token) return;
    ref.read(onlyTasksChatIdsProvider.notifier)._add(chatId);
  }

  void _keepOnlyTasks(bool Function(String chatId) stays) =>
      ref.read(onlyTasksChatIdsProvider.notifier)._keep(stays);

  final _starts =
      StreamController<({String chatId, bool again, bool isOthers})>.broadcast(
        sync: true,
      );

  /// Each chat an event says starts an answer, not one that is only marked here. One
  /// that starts `again` counts as answering already, which changes nothing to listen
  /// to: the task of the answer before may still make a title. One that `isOthers`
  /// another person asked for, in a chat they share.
  Stream<({String chatId, bool again, bool isOthers})> get starts =>
      _starts.stream;

  /// The server's event that [chatId] starts an answer.
  void started(String chatId, {bool isOthers = false}) {
    final again = state.contains(chatId);
    setActive(chatId);
    if (!_starts.isClosed) {
      _starts.add((chatId: chatId, again: again, isOthers: isOthers));
    }
  }

  final _idle = StreamController<String>.broadcast(sync: true);

  /// Each chat the server says runs nothing, or no answer, any more; never one
  /// that only lost its mark, as all do when another account comes into use.
  ///
  /// It can say so twice of an answer: its list names a chat only until the
  /// answer is finished ([endedHere] goes by that), and the event comes once the
  /// follow-ups and the title are made too, which can take far longer.
  Stream<String> get idle => _idle.stream;

  /// The server says that nothing runs in [chatId] any more.
  void ended(String chatId) {
    setInactive(chatId);
    if (!_idle.isClosed) _idle.add(chatId);
  }

  /// [ended], for an answer to a question asked at [token].
  void endedIfUnchanged(String chatId, int? token) {
    if (_activationToken[chatId] == token) ended(chatId);
  }

  /// Mark a chat as active (background task running).
  /// A delayed task receipt must respect any socket update since the request.
  void setActive(String chatId, {int? since}) {
    if (since != null && (_changedAt[chatId] ?? 0) > since) return;
    _activationToken[chatId] = _changedAt[chatId] = ++_seq;
    _endedHere.remove(chatId);
    _keepOnlyTasks((id) => id != chatId);
    if (state.contains(chatId)) return;
    state = {...state, chatId};
  }

  /// Mark a chat as inactive (background task completed).
  void setInactive(String chatId) {
    _changedAt[chatId] = ++_seq;
    _activationToken.remove(chatId);
    _endedHere.remove(chatId);
    if (!state.contains(chatId)) return;
    state = {...state}..remove(chatId);
    _keepOnlyTasks((id) => id != chatId);
  }

  /// A mark to take before asking the server, for [setAll]'s `since`, for
  /// [clear] or for [endedSince].
  int mark() => ++_seq;

  /// Whether the server said after [mark] that nothing runs in [chatId]: what it was
  /// asked before then is older.
  bool endedSince(String chatId, int mark) =>
      !state.contains(chatId) && (_changedAt[chatId] ?? 0) > mark;

  /// Drops the chats active at [mark]; one an event started after it stays.
  void clear(int mark) {
    _changedAt.removeWhere((_, at) => at <= mark);
    _activationToken.removeWhere((id, _) => !_changedAt.containsKey(id));
    final kept = state.where(_changedAt.containsKey).toSet();
    _endedHere.retainAll(kept);
    state = kept.isEmpty ? const <String>{} : kept;
    _keepOnlyTasks(kept.contains);
  }

  /// The current activation token for [chatId], or null if not active. Capture
  /// this before an async task-registry check, then pass it to
  /// [setInactiveIfUnchanged] so a racing [setActive] cannot be clobbered.
  int? activationToken(String chatId) => _activationToken[chatId];

  /// Clear [chatId] only if it has not been (re)activated since [token] was
  /// captured — guards an async optimistic clear against a racing setActive
  /// (e.g. a new stream starting for the same chat before the lookup resolves).
  void setInactiveIfUnchanged(String chatId, int? token) {
    // The lookup may outlive the container (a shutdown, a test's end).
    if (!ref.mounted || _activationToken[chatId] != token) return;
    setInactive(chatId);
  }

  /// Replaces the whole set from a server response. With [since], a chat
  /// an event started or ended after that [mark] keeps the event's state:
  /// the response may have been read before it.
  void setAll(Set<String> chatIds, {int? since}) {
    final next = since == null
        ? chatIds
        : <String>{
            for (final id in chatIds)
              if ((_changedAt[id] ?? 0) <= since) id,
            for (final id in state)
              if ((_changedAt[id] ?? 0) > since) id,
          };
    final token = ++_seq;
    _activationToken.removeWhere((id, _) => !next.contains(id));
    for (final id in next) {
      // The response's chats start anew; one an event started keeps its own.
      if (since == null || (_changedAt[id] ?? 0) <= since) {
        _activationToken[id] = token;
      }
    }
    if (since == null) _changedAt.clear();
    _endedHere.retainAll(next);
    final ended = since == null ? const <String>{} : state.difference(next);
    // As old as the question: it says nothing of what was asked later ([endedSince]).
    for (final id in ended) {
      _changedAt[id] = since!;
    }
    state = next;
    _keepOnlyTasks(next.contains);
    if (!_idle.isClosed) ended.forEach(_idle.add);
  }
}

/// The chats whose tool call waits for the user to allow or deny it, which
/// Open WebUI 0.13 reports with each `chat:active` event and on each chat-list
/// row. Older servers never report one, so the set stays empty.
@Riverpod(keepAlive: true)
class PendingApprovalChatIds extends _$PendingApprovalChatIds {
  @override
  Set<String> build() {
    ref.onDispose(_answered.close);
    return const <String>{};
  }

  final _answered = StreamController<String>.broadcast(sync: true);

  /// Each chat an event says no longer waits, also when the set had already
  /// left it out (a clear dropped it), which changes nothing to listen to.
  /// And each one [forgetDropped] forgets.
  Stream<String> get answered => _answered.stream;

  int _seq = 0;
  final Map<String, int> _changedAt = {};
  final _dropped = <String>{};

  /// The chats to ask the server about: those that wait, and those a clear
  /// dropped, which answers nothing, until the server speaks of them again.
  Set<String> get unanswered => {...state, ..._dropped};

  /// Forgets what a clear dropped, and ends its alerts: another account or
  /// person came into use, who may have no chat to ask the server about.
  void forgetDropped() {
    final gone = [..._dropped];
    _dropped.clear();
    if (!_answered.isClosed) gone.forEach(_answered.add);
  }

  /// Whether the set holds a list the server gave ([setAll] with `since`)
  /// since it was last cleared, not only the events heard before it.
  bool get loaded => _loaded;
  bool _loaded = false;

  /// How many times the set was cleared ([clear], [setAll] without `since`).
  int get clears => _clears;
  int _clears = 0;

  /// Records whether [chatId] waits for an approval.
  void set(String chatId, {required bool pending}) {
    _changedAt[chatId] = ++_seq;
    _dropped.remove(chatId);
    if (state.contains(chatId) == pending) {
      if (!pending && !_answered.isClosed) _answered.add(chatId);
      return;
    }
    state = pending ? {...state, chatId} : ({...state}..remove(chatId));
  }

  /// A mark to take before asking the server, for [setAll]'s `since`, or for
  /// [clear].
  int mark() => _seq;

  /// Drops the chats waiting at [mark], as [setAll] without `since` drops all:
  /// one an event told of after it waits on.
  void clear(int mark) {
    _changedAt.removeWhere((_, at) => at <= mark);
    final kept = state.where(_changedAt.containsKey).toSet();
    _loaded = false;
    _clears++;
    _dropped.addAll(state.difference(kept));
    state = kept.isEmpty ? const <String>{} : kept;
  }

  /// Replaces the whole set from a server response. With [since], a chat
  /// whose state an event changed after that [mark] keeps the event's state:
  /// the response may have been read before it.
  void setAll(Set<String> chatIds, {int? since}) {
    if (since == null) {
      _changedAt.clear();
      _loaded = false;
      _clears++;
      _dropped.addAll(state);
      state = chatIds;
      return;
    }
    _loaded = true;
    _dropped.clear();
    final next = <String>{
      for (final id in chatIds)
        if ((_changedAt[id] ?? 0) <= since) id,
      for (final id in state)
        if ((_changedAt[id] ?? 0) > since) id,
    };
    state = next;
  }
}

/// Keeps global chat task state and generated titles synchronized.
///
/// OpenWebUI's sidebar both bulk-fetches active chats on load and listens for
/// `chat:active` events for any chat. This provider mirrors that: it
/// bulk-fetches on cold open + socket reconnect (`setAll`) and registers a
/// GLOBAL chat handler so generations started by other sessions/devices light
/// up the sidebar spinner and `chat:title` events update durable list state.
/// The same handler hears that an administrator changed the account's access.
///
/// Without a live connection (a proxy that refuses it) nothing says that an
/// answer has ended: the server is asked, while a chat counts as answering.
@Riverpod(keepAlive: true)
class ActiveChatsSync extends _$ActiveChatsSync {
  SocketEventSubscription? _globalActiveSub;
  StreamSubscription<void>? _reconnectSub;
  SocketService? _boundSocket;
  ApiService? _boundApi;
  String? _accountId;

  // As last heard. A listener here runs in the middle of a refresh, and must
  // not read what that refresh rebuilds: the read builds it before all it
  // follows is ready, and it is then built a second time.
  SocketService? _socket;
  Object? _boundAuthSessionEpoch;
  int _bindingGeneration = 0;

  /// The question whose answer counts on this connection. Null when none was
  /// asked since it was made, or the last one failed: the next list asks.
  Object? _asked;

  /// How long after the last answer the server is asked again how the
  /// answering chats stand ([_askUnconnected]), and at most, while it can't be
  /// reached.
  static const _askEvery = Duration(seconds: 3);
  static const _askAtMost = Duration(seconds: 30);
  Timer? _askAgain;

  /// Whether a chat was answering while there was no live connection, and the
  /// server hasn't been asked about it since: its end was then not heard.
  bool _unheard = false;

  @override
  void build() {
    ref.listen(activeChatIdsProvider, (_, chats) {
      if (chats.isNotEmpty) _askAgain ??= Timer(_askEvery, _askUnconnected);
    }, fireImmediately: true);
    ref.onDispose(() {
      _askAgain?.cancel();
      _askAgain = null;
      _bindingGeneration++;
      _asked = null;
      _globalActiveSub?.dispose();
      _globalActiveSub = null;
      _reconnectSub?.cancel();
      _reconnectSub = null;
    });

    _boundApi = ref.read(apiServiceProvider);
    _accountId = _boundApi?.serverConfig.id;
    _boundAuthSessionEpoch = ref.read(openWebUiAuthSessionEpochProvider);
    _bindSocket(_socket = ref.read(socketServiceProvider));
    ref.listen<SocketService?>(socketServiceProvider, (prev, next) {
      _bindSocket(_socket = next);
      // An answer still on its way was asked for over the socket before.
      if (_boundSocket != null) _refreshSoon();
    });
    ref.listen<ApiService?>(apiServiceProvider, (prev, next) {
      if (identical(prev, next)) return;
      _boundApi = next;
      _bindSocket(_socket, force: true);
      // Between two clients there can be none: that is no other account.
      final another = next != null && next.serverConfig.id != _accountId;
      if (another) _accountId = next.serverConfig.id;
      _clearSoon(anotherAccount: another);
      // The same account reached another way keeps its list, which is then
      // not given again.
      _refreshSoon();
    });
    ref.listen<Object>(openWebUiAuthSessionEpochProvider, (prev, next) {
      if (identical(prev, next)) return;
      _boundAuthSessionEpoch = next;
      _bindSocket(_socket, force: true);
      _clearSoon();
    });

    // Asks once the list is there, and again after a question that failed.
    ref.listen<AsyncValue<List<Conversation>>>(conversationsProvider, (
      prev,
      next,
    ) {
      _refreshSoon();
    }, fireImmediately: true);
  }

  void _bindSocket(SocketService? socket, {bool force = false}) {
    final api = _boundApi;
    if (socket != null &&
        (api == null || socket.serverConfig.id != api.serverConfig.id)) {
      // During an async server switch socketServiceProvider intentionally
      // exposes the retiring service as a connectivity fallback. Never bind
      // that A socket to B's API/global active-chat state.
      socket = null;
    }
    if (!force && identical(socket, _boundSocket)) {
      return;
    }
    final generation = ++_bindingGeneration;
    _untilIdle.clear();
    _asked = null;
    final authSessionEpoch = _boundAuthSessionEpoch;
    _boundSocket = socket;
    _globalActiveSub?.dispose();
    _globalActiveSub = null;
    _reconnectSub?.cancel();
    _reconnectSub = null;
    if (socket == null) {
      // Logout / session teardown: the socket the spinners were derived from is
      // gone. Drop the whole set so a stale `generating` indicator cannot
      // survive into the next session.
      _clearSoon();
      return;
    }

    // All selectors null => `_shouldDeliver` treats this as a wildcard handler.
    // requireFocus:false so background generations on other chats still update
    // the badge.
    _globalActiveSub = socket.addChatEventHandler(
      requireFocus: false,
      handler: (map, _) {
        if (generation != _bindingGeneration ||
            !identical(socket, _boundSocket) ||
            !identical(socket, ref.read(socketServiceProvider)) ||
            !identical(_boundApi, ref.read(apiServiceProvider)) ||
            !identical(
              authSessionEpoch,
              ref.read(openWebUiAuthSessionEpochProvider),
            )) {
          return;
        }
        _handleChatActiveEvent(map);
        _handleChatTitleEvent(map);
        _handleChatTasksEvent(map);
        _handleAccessEvent(map);
        _handleReplyFinished(socket!, map);
      },
    );

    // Redis task state may have changed while disconnected: refresh on connect.
    _reconnectSub = socket.onReconnect.listen((_) {
      if (generation != _bindingGeneration ||
          !identical(socket, _boundSocket) ||
          !identical(socket, ref.read(socketServiceProvider)) ||
          !identical(_boundApi, ref.read(apiServiceProvider)) ||
          !identical(
            authSessionEpoch,
            ref.read(openWebUiAuthSessionEpochProvider),
          )) {
        return;
      }
      _asked = null;
      _refreshListed();
      unawaited(ref.read(userPermissionsRereadsProvider).changed());
    });
  }

  /// [_refreshListed] for a listener here, once the providers due for a new
  /// value have it: only then does the list say whether it is the new one.
  /// Waited for, not brought on: reading them now would build the socket and
  /// more ahead of their turn, in the middle of a sign-in too.
  void _refreshSoon() => _refreshWaits ??= afterRefresh(ref.container, () {
    _refreshWaits = null;
    if (ref.mounted) _refreshListed();
  });

  /// One wait at a time: it reads what there is once it is over.
  Future<void>? _refreshWaits;

  /// Empties both sets, which were another session's, once the refresh a
  /// listener here is told in is over. What follows them can have its new value
  /// in that refresh already, and would get another. What the new session's
  /// socket says until then stays.
  void _clearSoon({bool anotherAccount = false}) {
    _clearWanted = (
      active: ref.read(activeChatIdsProvider.notifier).mark(),
      pending: ref.read(pendingApprovalChatIdsProvider.notifier).mark(),
    );
    _forgetWanted |= anotherAccount;
    unawaited(
      afterRefresh(ref.container, () {
        if (ref.mounted) _clear();
      }),
    );
  }

  /// The marks of the last request to empty them, null when none waits.
  ({int active, int pending})? _clearWanted;
  bool _forgetWanted = false;

  void _clear() {
    final wanted = _clearWanted;
    if (wanted == null) return;
    final forget = _forgetWanted;
    _clearWanted = null;
    _forgetWanted = false;
    ref.read(activeChatIdsProvider.notifier).clear(wanted.active);
    final approvals = ref.read(pendingApprovalChatIdsProvider.notifier)
      ..clear(wanted.pending);
    if (forget) approvals.forgetDropped();
  }

  /// Asks the server about its account's chats listed now, unless this
  /// connection has asked. Others are none of its business: Direct and
  /// LibreChat chats, and those of the account before while the list still
  /// shows them. A list that loads again asks when it is there, as it can
  /// hold chats the one shown does not.
  void _refreshListed() {
    if (_asked != null) return;
    final accountId = ref.read(apiServiceProvider)?.serverConfig.id;
    final listed = ref.read(conversationsProvider);
    final rows = listed.asData?.value;
    if (accountId == null ||
        rows == null ||
        listed.isLoading ||
        ref.read(conversationsProvider.notifier).openWebUiAccountOf(rows) !=
            accountId) {
      return;
    }
    unawaited(
      _refresh([
        for (final chat in rows)
          if (conversationUsesOpenWebUiStorage(chat)) chat.id,
      ]),
    );
  }

  /// Ends the mark of each chat the server runs nothing in, as `chat:active`
  /// would, where no live connection brings that, and once more when one comes.
  /// With one, only those whose answer ended here, ever less often
  /// ([_askEnded]). A chat marked again since it was asked for stays, and so
  /// does one the server says nothing of, which keeps no other from being asked
  /// for.
  Future<void> _askUnconnected([Duration waited = _askEvery]) async {
    final timer = _askAgain;
    var next = _askEvery;
    final api = ref.read(apiServiceProvider);
    final connected = _socket?.isConnected == true;
    if (!connected) _unheard = true;
    final chats = ref.read(activeChatIdsProvider.notifier);
    final foreground =
        ref.read(appLifecycleProvider).current?.isBackground != true;
    if (api != null && !_unheard && chats.endedHere.isNotEmpty && foreground) {
      await _askEnded(api, chats);
      if (!ref.mounted || !identical(timer, _askAgain)) return;
      next = waited * 2 > _askAtMost ? _askAtMost : waited * 2;
    } else if (api != null && _unheard && foreground) {
      var (answered, failed) = (false, false);
      // This account's tasks say nothing of another person's answer there.
      final ended = chats.endedHere;
      if (ended.isNotEmpty) {
        await _askEnded(api, chats) ? answered = true : failed = true;
        if (!ref.mounted || !identical(timer, _askAgain)) return;
      }
      for (final id in ref.read(activeChatIdsProvider).difference(ended)) {
        // One not made on the server yet, of which it can say nothing. A
        // temporary chat it knows by its session.
        if (isTemporaryChat(id) && temporaryChatSessionOf(id) == null) continue;
        final token = chats.activationToken(id);
        bool? runs;
        var reached = true;
        try {
          runs = (await api.getTaskIdsByChat(id)).isNotEmpty;
        } catch (error) {
          // Never that it has no such chat: it says then that nothing runs.
          final status = error is DioException
              ? error.response?.statusCode
              : null;
          reached = status != null && !const {502, 503, 504}.contains(status);
        }
        if (!ref.mounted || !identical(timer, _askAgain)) return;
        if (!identical(api, ref.read(apiServiceProvider))) break;
        if (runs == false) chats.endedIfUnchanged(id, token);
        runs == null ? failed = true : answered = true;
        if (!reached) {
          // Nor would it answer about the others.
          answered = false;
          break;
        }
      }
      if (connected && !failed) _unheard = false;
      if (failed && !answered) {
        next = waited * 2 > _askAtMost ? _askAtMost : waited * 2;
      }
    }
    _askAgain = ref.read(activeChatIdsProvider).isEmpty
        ? null
        : Timer(next, () => _askUnconnected(next));
  }

  /// Ends the mark of each chat whose answer ended here once nobody's runs in
  /// it ([ActiveChatIds.endedHere]): asked for the chat, as its list row is, not
  /// for this account's tasks in it. Whether the server answered.
  Future<bool> _askEnded(ApiService api, ActiveChatIds chats) async {
    final tokens = {
      for (final id in chats.endedHere) id: chats.activationToken(id),
    };
    final Set<String> running;
    try {
      running = (await api.checkChatActivity(tokens.keys.toList())).active;
    } catch (_) {
      return false;
    }
    if (!ref.mounted || !identical(api, ref.read(apiServiceProvider))) {
      return false;
    }
    for (final MapEntry(key: id, value: token) in tokens.entries) {
      if (!running.contains(id)) chats.endedIfUnchanged(id, token);
    }
    return true;
  }

  void _handleChatActiveEvent(Map<String, dynamic> map) {
    final data = map['data'];
    if (data is! Map || data['type'] != 'chat:active') {
      return;
    }
    final payload = data['data'];
    final active = payload is Map ? payload['active'] : null;
    if (active is! bool) {
      return;
    }
    final chatId = _extractChatEventId(map);
    if (chatId == null || chatId.isEmpty) {
      return;
    }
    final notifier = ref.read(activeChatIdsProvider.notifier);
    if (active) {
      // Only what a chat's other readers hear names who asked.
      final asker = map['user_id'];
      final me = ref.read(currentUserProvider2)?.id;
      notifier.started(
        chatId,
        isOthers: asker is String && me != null && asker != me,
      );
    } else {
      notifier.ended(chatId);
      final idle = _untilIdle[chatId];
      if (idle != null && !idle.isCompleted) idle.complete();
    }
    // Every event names the approval state on 0.13; older servers name none,
    // and nothing waits for one there.
    ref
        .read(pendingApprovalChatIdsProvider.notifier)
        .set(
          chatId,
          pending: payload is Map && payload['pending_approval'] == true,
        );
  }

  /// Fetches a chat whose reply is over where nothing follows the chat, as
  /// its page would: it was left meanwhile, or asked from another device. Only
  /// then does its row say Unread, as a notification of the reply says now.
  ///
  /// A reply that isn't streamed is told of before the server saves it. The copy
  /// is then without it, and is fetched once more as nothing runs in the chat any
  /// more. A server too old to say that leaves it to the next sync.
  ///
  /// With no other answer on its way the chat no longer counts as answering,
  /// though the server may still make its title.
  void _handleReplyFinished(SocketService socket, Map<String, dynamic> map) {
    final id = const NotificationEventClassifier().chatOfEndedReply(map);
    if (id == null || isTemporaryChat(id) || socket.followsChat(id)) return;
    final generation = _bindingGeneration;
    final idle = _untilIdle[id] = Completer<void>();
    final chats = ref.read(activeChatIdsProvider.notifier);
    final token = chats.activationToken(id);
    unawaited(() async {
      final saved = await _fetchFinishedReply(id, map['message_id']);
      if (saved &&
          token != null &&
          await _answersAreOver(id) &&
          ref.mounted &&
          generation == _bindingGeneration) {
        chats.onlyTasksLeft(id, token);
      }
      if (!saved) await idle.future;
      if (identical(_untilIdle[id], idle)) _untilIdle.remove(id);
      if (saved ||
          !ref.mounted ||
          generation != _bindingGeneration ||
          socket.followsChat(id)) {
        return;
      }
      await _fetchFinishedReply(id, map['message_id']);
    }());
  }

  /// The chats a finished reply is being fetched in, each until the server says
  /// that nothing runs there.
  final _untilIdle = <String, Completer<void>>{};

  Future<bool> _answersAreOver(String chatId) async {
    if (!ref.mounted) return false;
    final messages = ref.read(appDatabaseProvider)?.messagesDao;
    try {
      return await messages?.hasUnfinishedAnswer(chatId) == false;
    } catch (_) {
      // Its database closed meanwhile: the server's word ends the mark.
      return false;
    }
  }

  /// Whether the chat is stored with reply [messageId] finished.
  Future<bool> _fetchFinishedReply(String chatId, Object? messageId) async {
    final database = ref.read(appDatabaseProvider);
    try {
      await ref.read(syncEngineProvider.notifier).pullChatNow(chatId);
      return messageId is! String ||
          await database?.messagesDao.answerFinished(chatId, messageId) !=
              false;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'finished-reply-not-fetched',
        scope: 'chat/global-sync',
        error: error,
        stackTrace: stackTrace,
        data: {'chatId': chatId},
      );
      return false;
    }
  }

  /// Open WebUI's web client reads what the account may do again on this one.
  void _handleAccessEvent(Map<String, dynamic> map) {
    final data = map['data'];
    if (data is! Map || data['type'] != 'access:updated') return;
    unawaited(ref.read(userPermissionsRereadsProvider).changed());
  }

  void _handleChatTasksEvent(Map<String, dynamic> map) {
    final data = map['data'];
    // Open WebUI 0.14.0 calls the checklist to-dos.
    final type = data is Map ? data['type'] : null;
    if (type != 'chat:message:tasks' && type != 'chat:message:todos') return;
    final payload = (data as Map)['data'];
    final tasks = payload is Map ? payload['todos'] ?? payload['tasks'] : null;
    final chatId = _extractChatEventId(map);
    if (tasks is! List || chatId == null || chatId.isEmpty) return;
    ref.read(conversationsProvider.notifier).applyServerTasks(chatId, [
      for (final task in tasks)
        if (task is Map) Map<String, dynamic>.from(task),
    ]);
  }

  void _handleChatTitleEvent(Map<String, dynamic> map) {
    final data = map['data'];
    if (data is! Map || data['type'] != 'chat:title') {
      return;
    }
    final payload = data['data'];
    final title = switch (payload) {
      String value => value.trim(),
      Map value when value['title'] is String =>
        (value['title'] as String).trim(),
      _ => '',
    };
    final chatId = _extractChatEventId(map);
    if (chatId == null || chatId.isEmpty || title.isEmpty) {
      return;
    }

    DebugLogger.log(
      'generated-title-received',
      scope: 'chat/global-sync',
      data: {'chatId': chatId},
    );

    ref
        .read(conversationsProvider.notifier)
        .applyServerGeneratedTitle(chatId, title);
  }

  String? _extractChatEventId(Map<String, dynamic> map) {
    final direct = map['chat_id'] ?? map['chatId'];
    if (direct != null) {
      return direct.toString();
    }
    final data = map['data'];
    if (data is Map) {
      final outer = data['chat_id'] ?? data['chatId'];
      if (outer != null) {
        return outer.toString();
      }
      final inner = data['data'];
      if (inner is Map) {
        final nested = inner['chat_id'] ?? inner['chatId'];
        if (nested != null) {
          return nested.toString();
        }
      }
    }
    return null;
  }

  Future<void> _refresh(List<String> chatIds) async {
    final api = ref.read(apiServiceProvider);
    if (api == null) {
      return;
    }
    // Whoever asks: the server is told of no chat of the last session's, and
    // what it answers is not emptied with them.
    _clear();
    final ids = chatIds
        .where((id) => id.isNotEmpty && !isTemporaryChat(id))
        .toList();
    final approvals = ref.read(pendingApprovalChatIdsProvider.notifier);
    if (ids.isEmpty && approvals.unanswered.isEmpty) return;
    final socket = _boundSocket;
    final asked = _asked = Object();
    var answered = false;
    final authSessionEpoch = _boundAuthSessionEpoch;
    final activeMark = ref.read(activeChatIdsProvider.notifier).mark();
    final pendingMark = approvals.mark();
    try {
      final activity = await api.checkChatActivity(
        ids,
        waiting: approvals.unanswered,
      );
      if (!identical(asked, _asked) ||
          !identical(api, ref.read(apiServiceProvider)) ||
          !identical(socket, ref.read(socketServiceProvider)) ||
          !identical(
            authSessionEpoch,
            ref.read(openWebUiAuthSessionEpochProvider),
          )) {
        return;
      }
      ref
          .read(activeChatIdsProvider.notifier)
          .setAll(activity.active, since: activeMark);
      ref
          .read(pendingApprovalChatIdsProvider.notifier)
          .setAll(activity.pendingApproval, since: pendingMark);
      answered = true;
    } catch (error, stackTrace) {
      DebugLogger.error(
        'active-chats refresh failed',
        scope: 'chat/active-sync',
        error: error,
        stackTrace: stackTrace,
      );
    } finally {
      if (!answered && identical(asked, _asked)) _asked = null;
    }
  }
}

/// Resolves socket transport availability from backend configuration.
///
/// Used by both the sync [socketTransportOptionsProvider] and the
/// [BackendConfigNotifier] to ensure consistent resolution logic.
SocketTransportAvailability _resolveTransportAvailability(
  BackendConfig config,
) {
  if (config.websocketOnly) {
    return const SocketTransportAvailability(
      allowPolling: false,
      allowWebsocketOnly: true,
    );
  }

  if (config.pollingOnly) {
    return const SocketTransportAvailability(
      allowPolling: true,
      allowWebsocketOnly: false,
    );
  }

  return const SocketTransportAvailability(
    allowPolling: true,
    allowWebsocketOnly: true,
  );
}
