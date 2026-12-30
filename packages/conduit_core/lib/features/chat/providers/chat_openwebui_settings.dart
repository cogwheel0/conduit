part of 'chat_providers.dart';

/// Chat-level generation settings picked before the chat exists.
///
/// They ride into the first durable chat blob (or the first server create), so
/// the turn that creates the chat is already sent with them. In memory only: a
/// different account or an opened chat never inherits them.
///
/// The draft belongs to one server, API and sign-in session. The API object
/// stays the same when another account signs in on the same server, so the
/// auth-session epoch is part of the owner too: it changes on every sign-in,
/// sign-out and account switch, and the draft is dropped with it.
class PendingOpenWebUiChatSettings extends Notifier<Map<String, dynamic>> {
  /// The sends making the new chat that took these settings as they began.
  final Set<Object> _takenBy = <Object>{};

  @override
  Map<String, dynamic> build() {
    _takenBy.clear();
    ref.watch(apiServiceProvider);
    ref.watch(openWebUiAuthSessionEpochProvider);
    ref.listen<Conversation?>(activeConversationProvider, (_, next) {
      if (next == null) return;
      _takenBy.clear();
      if (state.isNotEmpty) state = const <String, dynamic>{};
    });
    return const <String, dynamic>{};
  }

  /// A send making the new chat took these settings as it began, and the
  /// chat is not open yet: a change now would not reach it.
  bool get taken => _takenBy.isNotEmpty;

  void replace(Map<String, dynamic> params) {
    state = Map<String, dynamic>.unmodifiable(openWebUiChatParamsFrom(params));
  }
}

/// Runs [send], which takes the settings for the new chat as it begins when
/// no chat is open: until it ends, or a chat opens,
/// [PendingOpenWebUiChatSettings.taken] says so to whoever would change them.
Future<T> _whileNewChatSettingsTaken<T>(
  dynamic ref,
  Future<T> Function() send,
) async {
  if (ref.read(activeConversationProvider) != null) return send();
  final pending = ref.read(
    pendingOpenWebUiChatSettingsProvider.notifier,
  ) as PendingOpenWebUiChatSettings;
  final token = Object();
  pending._takenBy.add(token);
  try {
    return await send();
  } finally {
    pending._takenBy.remove(token);
  }
}

final pendingOpenWebUiChatSettingsProvider =
    NotifierProvider<PendingOpenWebUiChatSettings, Map<String, dynamic>>(
      PendingOpenWebUiChatSettings.new,
    );

/// What the signed-in user may edit on a chat. A permission set that can't be
/// read goes by the server's last word, and grants nothing without one, while a
/// permission the server simply does not report follows the web client's default
/// (allowed).
///
/// The permissions come from the shared [userPermissionsProvider], which owns
/// the transport: it sends with the auth snapshot of the session it was built
/// for and refuses an answer that arrives after the account changed. This
/// provider adds no request of its own. The API object and even the user id can
/// survive a sign-out and back in, so the auth-session epoch is also compared
/// after the await: a late answer for an earlier session is denied rather than
/// handed to the new one.
final openWebUiChatSettingsAccessProvider =
    FutureProvider<OpenWebUiChatSettingsAccess>((ref) async {
      if (ref.watch(reviewerModeProvider)) {
        return OpenWebUiChatSettingsAccess.denied;
      }
      final api = ref.watch(apiServiceProvider);
      final user = ref.watch(currentUserProvider2);
      final epoch = ref.watch(openWebUiAuthSessionEpochProvider);
      if (api == null || user == null) {
        return OpenWebUiChatSettingsAccess.denied;
      }
      if (user.role == 'admin') return OpenWebUiChatSettingsAccess.all;
      try {
        final permissions = await ref.watch(userPermissionsProvider.future);
        if (!ref.mounted ||
            !identical(api, ref.read(apiServiceProvider)) ||
            !identical(epoch, ref.read(openWebUiAuthSessionEpochProvider)) ||
            user.id != ref.read(currentUserProvider2)?.id) {
          return OpenWebUiChatSettingsAccess.denied;
        }
        return OpenWebUiChatSettingsAccess.fromPermissions(
          role: user.role,
          permissions: permissions,
        );
      } catch (_) {
        final known = ref.mounted ? ref.read(accountPermissionsProvider) : null;
        return known == null
            ? OpenWebUiChatSettingsAccess.denied
            : OpenWebUiChatSettingsAccess.fromPermissions(
                role: user.role,
                permissions: known,
              );
      }
    });

/// What the chat overflow offers for per-chat settings.
enum OpenWebUiChatSettingsMenuEntry {
  /// Nothing: not an Open WebUI model/chat, or nothing to show.
  none,

  /// The editor: Advanced is on and the account may edit.
  editor,

  /// A read-only "applied" summary: saved settings are in effect but the
  /// editor is not available (Advanced is off, or the account may not edit).
  applied,
}

/// Decides the overflow entry for the active chat or draft.
///
/// Saved settings apply to a chat whether or not this is offered; this only
/// decides what the user can see and change. Hidden for Hermes and on-device
/// models (their requests never carry these params), for another user's chat,
/// and for any chat that is not an Open WebUI chat.
final openWebUiChatSettingsMenuEntryProvider =
    Provider<OpenWebUiChatSettingsMenuEntry>(
      (ref) => openWebUiChatSettingsMenuEntryFor(
        ref.watch,
        model: ref.watch(selectedModelProvider),
        conversation: ref.watch(activeConversationProvider),
        draftParams: ref.watch(pendingOpenWebUiChatSettingsProvider),
      ),
    );

/// The rule behind [openWebUiChatSettingsMenuEntryProvider], for one chat a
/// host names rather than the one on screen: [model] is the chat's model (null
/// while it isn't known, as when the account's default can't be read),
/// [conversation] the chat (null for a new chat) and [draftParams] the
/// settings a new chat would be created with. Everything else (the account,
/// its permissions, Advanced) is read through [read], a `watch` or a `read`.
OpenWebUiChatSettingsMenuEntry openWebUiChatSettingsMenuEntryFor(
  ReasoningEffortReader read, {
  required Model? model,
  required Conversation? conversation,
  required Map<String, dynamic> draftParams,
}) {
  if (read(reviewerModeProvider)) {
    return OpenWebUiChatSettingsMenuEntry.none;
  }
  if (model != null) {
    if (isHermesModel(model) || isLibreChatModel(model)) {
      return OpenWebUiChatSettingsMenuEntry.none;
    }
    final binding = read(directModelRegistryProvider).resolve(model);
    if (binding != null && binding.source != DirectModelSource.openWebUi) {
      return OpenWebUiChatSettingsMenuEntry.none;
    }
  } else if (conversation == null ||
      !ModelService.saved(
        _savedModelId(conversation),
        conversation,
      ).isOpenWebUi) {
    // Not known yet, or not to be read: a stored chat still says whose it is.
    return OpenWebUiChatSettingsMenuEntry.none;
  }
  if (read(apiServiceProvider) == null) {
    return OpenWebUiChatSettingsMenuEntry.none;
  }

  if (conversation != null) {
    final isOpenWebUiChat =
        chatMutationOwnerScopeForConversation(asItsOwners(conversation)) ==
        openWebUiChatMutationOwnerScope(conversation.id);
    if (!isOpenWebUiChat ||
        isReadOnlySharedConversation(
          conversation,
          read(currentUserProvider2.select((user) => user?.id)),
        )) {
      return OpenWebUiChatSettingsMenuEntry.none;
    }
  }
  final hasSettings = conversation == null
      ? draftParams.isNotEmpty
      : conversation.chatParams.isNotEmpty;

  final canEdit =
      read(
        openWebUiChatSettingsAccessProvider,
      ).asData?.value.canEditAnything ??
      false;
  if (read(appSettingsProvider.select((s) => s.advancedFeaturesEnabled)) &&
      canEdit) {
    return OpenWebUiChatSettingsMenuEntry.editor;
  }
  return hasSettings
      ? OpenWebUiChatSettingsMenuEntry.applied
      : OpenWebUiChatSettingsMenuEntry.none;
}

/// What was last seen of one account's user-level generation settings.
typedef OpenWebUiGlobalSettings = ({
  Map<String, dynamic> params,
  String? systemPrompt,
});

/// What a turn gets from [OpenWebUiUserSettingsCache.read]: the settings, and
/// whether a read of the turn's [own] brought them.
typedef OpenWebUiTurnSettingsRead = ({
  Map<String, dynamic> settings,
  bool own,
});

/// The settings of the signed-in account as last read, in memory, and the one
/// read of them the turns share.
///
/// A turn goes by the copy when the server is slow or away, so it never goes
/// out without what the account has set. The copy is whole: it holds the keys
/// of the account's own tool servers, so it is never stored. It belongs to one
/// account and sign-in ([openWebUiSettingsOwnerKey]) and counts for an hour;
/// Open WebUI's own page goes by its copy for as long as it is open.
final class OpenWebUiUserSettingsCache {
  /// [time] and [pause], as `TurnsService` takes them, for a test that keeps
  /// the time itself.
  OpenWebUiUserSettingsCache({Clock? time, this.pause}) : _time = time;

  final Clock? _time;
  Clock get _clock => _time ?? clock;
  final Future<void> Function(Duration)? pause;

  /// Waits for [event], or until [limit] is over.
  Future<void> _within(Duration limit, Future<void> event) =>
      switch (pause) {
        final pause? => Future.any([event, pause(limit)]),
        null => event.timeout(limit, onTimeout: () {}),
      };

  static const Duration _lasts = Duration(hours: 1);

  _SettingsCopy? _copy;
  _SettingsRead? _last;

  /// Whose settings the server gave in this session: it has the route.
  Object? _given;

  /// The ledger: every read takes a number as it begins, and an answer counts
  /// only from a read that began after the line. [clear] moves it for all, a
  /// save for its account, as it begins and again as it ends.
  int _number = 0;
  int _cleared = 0;
  final _saves = <Object, ({int open, int line})>{};

  /// Completes, for a new one, as the line or the copy moves: who waits looks
  /// again.
  Completer<void> _moved = Completer<void>();
  void _tellMoved() {
    final moved = _moved;
    _moved = Completer<void>();
    moved.complete();
  }

  /// The number of a read that begins now, for [remember].
  int begin() => ++_number;

  /// Whether what is asked now is asked for a [read], which keeps the answer
  /// itself: kept by another as well, it would pass for a later read's.
  bool get reading => Zone.current[this] == true;

  bool _counts(Object ownerKey, int began) {
    final saves = _saves[ownerKey];
    return began > _cleared &&
        (saves == null || saves.open == 0 && began > saves.line);
  }

  /// Forgets everything at once, as the account signs out or gives way to
  /// another. A read still out makes no copy any more.
  void clear() {
    _copy = _last = _given = null;
    _saves.clear();
    _cleared = begin();
    _tellMoved();
  }

  /// The copy, while it counts.
  Map<String, dynamic>? copyFor(Object? ownerKey) =>
      _copyFor(ownerKey, _lasts)?.settings;

  /// Whether the copy is new enough for a stored message to go by it unasked.
  bool isFresh(Object? ownerKey) => _copyFor(ownerKey, _fresh) != null;

  _SettingsCopy? _copyFor(Object? ownerKey, Duration age, [DateTime? at]) =>
      switch (_copy) {
        final copy?
            when copy.owner == ownerKey &&
                (at ?? _clock.now()).difference(copy.at).abs() <= age =>
          copy,
        _ => null,
      };

  OpenWebUiGlobalSettings? recall(Object ownerKey) =>
      switch (copyFor(ownerKey)) {
        final settings? => _globalsIn(settings),
        null => null,
      };

  /// Keeps [settings], the server's whole answer to a read that began at
  /// [began] (now, when none is given), unless that is before the line or the
  /// copy comes from a later read. The copy is never made or changed any other
  /// way: neither what was saved nor what the server says it stored shows which
  /// of its defaults are in effect. With [none], the server has no such route.
  void remember(
    Object ownerKey,
    Map<String, dynamic> settings, {
    int? began,
    bool none = false,
  }) {
    final at = began ?? begin();
    if (!none && at > _cleared) _given = ownerKey;
    final copy = _copy;
    if (!_counts(ownerKey, at) ||
        copy != null && copy.owner == ownerKey && copy.began > at) {
      return;
    }
    _copy = (
      owner: ownerKey,
      settings: settings,
      began: at,
      at: _clock.now(),
    );
    _tellMoved();
  }

  /// A save of [ownerKey]'s settings begins, and ends as the result is called,
  /// however it went: its copy goes, and only a read from after it makes one.
  void Function() saving(Object? ownerKey) {
    if (ownerKey == null) return () {};
    final before = _saves[ownerKey];
    final session = _cleared;
    _saves[ownerKey] = (open: (before?.open ?? 0) + 1, line: begin());
    if (_copy?.owner == ownerKey) _copy = null;
    _tellMoved();
    return () {
      final now = _saves[ownerKey];
      if (_cleared != session || now == null) return;
      _saves[ownerKey] = (open: now.open - 1, line: begin());
      _tellMoved();
    };
  }

  /// The settings a turn of [ownerKey] goes by: from the read under way or a new
  /// one ([_SettingsRead]), else from the copy. Null when they can't be had in
  /// time, and the read's own error when it failed.
  ///
  /// Waits 10 seconds at most, or 3 with a copy to go by; both count from the
  /// start of the read, so a second turn does not wait again for a server that
  /// hangs. Once those 10 are up the read serves no other turn: a Retry asks
  /// anew. A read a save overtook does not count, ended or not, so within the
  /// same time the turn asks once more, when the save is through; it has 10
  /// seconds then if the save took its copy. What a later read brought meanwhile
  /// serves every turn at once. With [stored], the message was stored on a read
  /// and goes by the copy of the last minute; once it has waited longer,
  /// something may have been switched off elsewhere. [brief] (a message being stored)
  /// waits 3 seconds without a copy too, on a read no older.
  ///
  /// With [own], the turn joins no read and takes nothing another one brought,
  /// but the copy once its time is up; [needed] takes no copy even then, and
  /// waits the 10 seconds. A turn that waited for another read before counts its
  /// time from [since].
  ///
  /// Once the session has ended there is nothing for the turn, and nothing more
  /// is asked.
  Future<OpenWebUiTurnSettingsRead?> read(
    Object? ownerKey, {
    required Future<Map<String, dynamic>> Function() first,
    required Future<Map<String, dynamic>> Function() again,
    required bool Function() current,
    bool stored = false,
    bool brief = false,
    bool own = false,
    bool needed = false,
    Stopwatch? since,
  }) async {
    final asked = since ?? (steadyStopwatch(_clock)..start());
    // One that counted as the turn asked still does when its wait is over, also
    // where the clock was set meanwhile.
    final askedAt = _clock.now().subtract(asked.elapsed);
    _SettingsCopy? copy() => needed
        ? null
        : _copyFor(ownerKey, _lasts, askedAt) ?? _copyFor(ownerKey, _lasts);
    OpenWebUiTurnSettingsRead? kept() => switch (copy()) {
      final copy? => (settings: copy.settings, own: false),
      _ => null,
    };
    if (stored && !own && !needed && isFresh(ownerKey)) {
      return kept();
    }
    var joinedAt = Duration.zero;
    Duration left() =>
        (brief || copy() != null ? _slow : _late) - joinedAt - asked.elapsed;
    bool counts(_SettingsRead read) =>
        ownerKey == null || _counts(ownerKey, read.began);

    bool saving() => (_saves[ownerKey]?.open ?? 0) > 0;
    // What a read later than [read] brought, the settings page's say.
    bool overtaken(_SettingsRead read) => switch (copy()) {
      final copy? => !own && copy.began > read.began,
      _ => false,
    };

    final session = _cleared;
    late _SettingsRead read;
    var joined = false;
    for (final once in [true, false]) {
      while (saving() && left() > Duration.zero && _cleared == session) {
        await _within(left(), _moved.future);
      }
      // The session ended meanwhile: nothing is asked for it any more.
      if (_cleared != session) return null;
      // Nor while a save is still under way: no answer would count.
      if (saving()) return kept();
      final last = _last;
      joined =
          !own &&
          last != null &&
          ownerKey != null &&
          last.owner == ownerKey &&
          !last.hasEnded &&
          last.age < _late &&
          counts(last) &&
          !overtaken(last) &&
          !(brief && copy() == null && last.age >= _slow);
      read = joined
          ? last
          : _last = _SettingsRead(
              _clock,
              ownerKey,
              begin(),
              () => runZoned(first, zoneValues: {this: true}),
              () => runZoned(again, zoneValues: {this: true}),
              counts: counts,
              mayHaveNone: () => ownerKey == null || _given != ownerKey,
              onAnswer: (read) {
                if (ownerKey != null && current()) {
                  remember(
                    ownerKey,
                    read.answer!,
                    began: read.began,
                    none: read.saysThereAreNone,
                  );
                }
              },
            );
      if (once) joinedAt = read.age;
      while (!read.hasEnded &&
          counts(read) &&
          !overtaken(read) &&
          left() > Duration.zero) {
        await _within(left(), Future.any([read.ended, _moved.future]));
      }
      if (counts(read) || overtaken(read) || left() <= Duration.zero) break;
    }

    if (_cleared != session) return null;
    if (overtaken(read)) return kept();
    if (read.answer case final answer? when counts(read)) {
      return (settings: answer, own: !joined);
    }
    if (copy() == null && read.answer == null && read.error != null) {
      throw read.error!;
    }
    return kept();
  }

  static const Duration _fresh = Duration(minutes: 1);
  static const Duration _slow = Duration(seconds: 3);
  static const Duration _late = Duration(seconds: 10);
}

/// The server's answer [settings] to a read of [owner]'s settings that began
/// at [began] and was answered [at].
typedef _SettingsCopy = ({
  Object owner,
  Map<String, dynamic> settings,
  int began,
  DateTime at,
});

/// One read of an account's settings. An error that comes back at once is
/// tried once more; a time-out is not, and the read is left to end by itself.
final class _SettingsRead {
  _SettingsRead(
    Clock time,
    this.owner,
    this.began,
    Future<Map<String, dynamic>> Function() first,
    Future<Map<String, dynamic>> Function() again, {
    required bool Function(_SettingsRead read) counts,
    required bool Function() mayHaveNone,
    required void Function(_SettingsRead read) onAnswer,
  }) : _age = steadyStopwatch(time)..start() {
    unawaited(_run(first, again, counts, mayHaveNone, onAnswer));
  }

  final Object? owner;
  final int began;
  final Stopwatch _age;
  Duration get age => _age.elapsed;

  Map<String, dynamic>? answer;
  Object? error;

  /// Whether [answer] is that the server keeps no such settings.
  bool saysThereAreNone = false;

  final _ended = Completer<void>();
  Future<void> get ended => _ended.future;
  bool get hasEnded => _ended.isCompleted;

  Future<void> _run(
    Future<Map<String, dynamic>> Function() first,
    Future<Map<String, dynamic>> Function() again,
    bool Function(_SettingsRead read) counts,
    bool Function() mayHaveNone,
    void Function(_SettingsRead read) onAnswer,
  ) async {
    var retry = false;
    Future<Map<String, dynamic>?> attempt(
      Future<Map<String, dynamic>> Function() read,
    ) async {
      try {
        return await read();
      } catch (error) {
        if (_isWithoutRoute(error) && mayHaveNone()) {
          saysThereAreNone = true;
          return const {};
        }
        this.error = error;
        retry = tailscaleRefusalIn(error) == null && !_timedOut(error);
        return null;
      }
    }

    try {
      answer = await attempt(first);
      if (answer == null && retry && counts(this)) {
        answer = await attempt(again);
      }
      if (answer != null) {
        onAnswer(this);
      } else {
        DebugLogger.warning('user-settings-unread', scope: 'chat/providers');
      }
    } catch (error) {
      // Nobody waits for this future, and the turns wait for the end.
      this.error = error;
    } finally {
      _ended.complete();
    }
  }

  static bool _timedOut(Object error) =>
      error is DioException &&
      const {
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type);

  /// Whether the server keeps no such settings: FastAPI's own answer for a route
  /// it lacks, which Open WebUI leaves as it is. Anything else with that status
  /// is a proxy speaking, and so is this from a server that gave them before. (Before 0.2.0, which brought these settings, a server
  /// with its web client answers with that client's page, and a 200.)
  static bool _isWithoutRoute(Object error) {
    final response = error is DioException ? error.response : null;
    return switch ((response?.statusCode, response?.data)) {
      (404, {'detail': 'Not Found'} && Map(length: 1)) => true,
      (405, {'detail': 'Method Not Allowed'} && Map(length: 1)) => true,
      _ => false,
    };
  }
}

final openWebUiUserSettingsCacheProvider = Provider<OpenWebUiUserSettingsCache>(
  (ref) => OpenWebUiUserSettingsCache(),
);

/// Has [api] tell the account's copy of what it reads and saves of the
/// settings, for whatever part of the app.
void keepOpenWebUiUserSettings(ProviderContainer container, ApiService api) {
  Object? owner(ApiAuthSnapshot? sender) =>
      sender == null || api.authSnapshotIsCurrent(sender)
      ? openWebUiSettingsOwnerKey(container, api)
      : null;
  final cache = container.read(openWebUiUserSettingsCacheProvider);
  api
    ..onUserSettingsRead = (sender) {
      if (cache.reading) return null;
      final asked = owner(sender);
      if (asked == null) return null;
      final began = cache.begin();
      return (settings) {
        if (owner(sender) == asked) {
          cache.remember(asked, settings, began: began);
        }
      };
    }
    // The account that asked for the change, which may have given way to
    // another by the time it is saved.
    ..userSettingsOwner = (() => owner(null))
    ..onUserSettingsSave = (sender, asked) =>
        cache.saving(asked ?? owner(sender));
}

/// Whose settings are read through [api]: the signed-in account and its
/// sign-in, to compare. Null when either is unknown.
Object? openWebUiSettingsOwnerKey(dynamic ref, Object? api) {
  if (api is! ApiService) return null;
  try {
    final userId = (ref.read(currentUserProvider2) as User?)?.id;
    if (userId == null || userId.isEmpty) return null;
    final Object session = ref.read(openWebUiAuthSessionEpochProvider);
    return (api.serverConfig.id, userId, session);
  } catch (_) {
    return null;
  }
}

OpenWebUiGlobalSettings _globalsIn(Map<String, dynamic> settings) => (
  params: Map<String, dynamic>.unmodifiable(
    openWebUiGlobalParamsFromSettings(settings) ?? const <String, dynamic>{},
  ),
  systemPrompt: _extractSystemPromptFromSettings(settings),
);

/// The account's global defaults to freeze into a turn being admitted.
///
/// Online, they are read through the credentials captured with [owner] (never
/// whoever is signed in by the time the answer arrives), or taken from the
/// copy ([OpenWebUiUserSettingsCache.read]). Null when they can't be had
/// promptly: the turn then reads them as it goes out, and is not sent without.
Future<OpenWebUiGlobalSettings?> _captureAdmissionGlobalSettings(
  dynamic ref, {
  required ChatMutationOwnerToken owner,
  required Object? ownerKey,
}) async {
  final api = owner.openWebUiApi;
  if (api is! ApiService || ownerKey == null) return null;
  final OpenWebUiUserSettingsCache cache = ref.read(
    openWebUiUserSettingsCacheProvider,
  );
  var online = true;
  try {
    online = ref.read(isOnlineProvider) as bool;
  } catch (_) {
    // Connectivity is unresolved: try the server, fall back on failure.
  }
  if (!online) return cache.recall(ownerKey);
  final ProviderContainer account = ref.read(_accountContainerProvider);
  Future<Map<String, dynamic>> read() =>
      api.getUserSettings(authSnapshot: owner.openWebUiAuthSnapshot);
  try {
    final answer = await cache.read(
      ownerKey,
      first: read,
      again: read,
      current: () => openWebUiSettingsOwnerKey(account, api) == ownerKey,
      brief: true,
    );
    return answer == null ? null : _globalsIn(answer.settings);
  } catch (_) {
    return null;
  }
}

/// The settings one Open WebUI turn is sent with, captured under its owner.
final class _OpenWebUiTurnSettings {
  const _OpenWebUiTurnSettings({
    required this.chatParams,
    required this.reasoningEffort,
    this.baseline,
  });

  /// The chat's own `params`, verbatim.
  final Map<String, dynamic> chatParams;

  /// The reasoning picker's value for the turn's model; only used when
  /// [chatParams] has no `reasoning_effort` of its own.
  final String? reasoningEffort;

  /// The global defaults and system message the turn was admitted with, when it
  /// is a replay of one. Null for a send that reads the globals live.
  final OpenWebUiAdmittedBaseline? baseline;
}

/// Resolves the chat-level settings for one turn.
///
/// A queued turn carries the [snapshot] it was admitted with and replays it
/// exactly. Otherwise the chat's stored params are read through [owner]'s own
/// database (never whichever chat happens to be on screen), falling back to
/// [conversation] only when that database has no row for the chat, as with a
/// temporary chat or a chat created moments ago whose pull has not landed.
Future<_OpenWebUiTurnSettings> _resolveOpenWebUiTurnSettings(
  OpenWebUiCompletionOwner owner, {
  required Conversation? conversation,
  required String? pickerReasoningEffort,
  OpenWebUiChatSettingsSnapshot? snapshot,
}) async {
  if (snapshot != null) {
    return _OpenWebUiTurnSettings(
      chatParams: snapshot.params,
      reasoningEffort: snapshot.reasoningEffort,
      baseline: snapshot.baseline,
    );
  }
  Map<String, dynamic>? stored;
  final database = owner.database;
  if (database != null) {
    try {
      stored = await database.chatsDao.getChatParams(owner.chatId);
    } catch (_) {
      // An unreadable row falls back to the in-memory copy below.
    }
  }
  return _OpenWebUiTurnSettings(
    chatParams: stored ?? conversation?.chatParams ?? const <String, dynamic>{},
    reasoningEffort: pickerReasoningEffort,
  );
}

/// Puts the system message this turn is sent with at the front of
/// [conversationMessages], unless one is already there. Chat `params.system`
/// (an explicit empty string included), then legacy `chat.system`, then the
/// user's global prompt; folder context is the server's to apply. A replayed
/// turn carries that result in [baseline] and sends it as admitted.
void _insertOpenWebUiSystemMessage(
  List<Map<String, dynamic>> conversationMessages, {
  required Map<String, dynamic> chatParams,
  required String? legacyChatSystem,
  required String? globalSystem,
  OpenWebUiAdmittedBaseline? baseline,
}) {
  final content = baseline != null
      ? baseline.systemMessage
      : resolveOpenWebUiSystemMessage(
          chatParams: chatParams,
          legacyChatSystem: legacyChatSystem,
          globalSystem: globalSystem,
        );
  if (content == null) return;
  final hasSystemMessage = conversationMessages.any(
    (m) => (m['role']?.toString().toLowerCase() ?? '') == 'system',
  );
  if (hasSystemMessage) return;
  conversationMessages.insert(0, <String, dynamic>{
    'role': 'system',
    'content': content,
  });
}

/// The snapshot a durable completion is admitted with: the chat's own params,
/// the picker's value, and the account's global defaults with the system
/// message they resolve to. Nothing in it is read again at replay, but
/// [globals] that could not be read, which are not the same as none set.
OpenWebUiChatSettingsSnapshot _admissionSettingsSnapshot(
  Map<String, dynamic> chatParams, {
  required String? pickerReasoningEffort,
  required OpenWebUiGlobalSettings? globals,
  required String? legacyChatSystem,
}) => OpenWebUiChatSettingsSnapshot(
  params: chatParams,
  reasoningEffort: pickerReasoningEffort,
  baseline: globals == null ? null : OpenWebUiAdmittedBaseline(
    globalParams: globals.params,
    systemMessage: resolveOpenWebUiSystemMessage(
      chatParams: chatParams,
      legacyChatSystem: legacyChatSystem,
      globalSystem: globals.systemPrompt,
    ),
  ),
);

enum OpenWebUiChatSettingsFailure {
  /// Not an Open WebUI chat (Direct, Apple, Hermes) or no longer addressable.
  notEditable,

  /// The account may not change what was asked for.
  permissionDenied,

  /// The server, account, sign-in session or chat changed while saving, or
  /// a new chat's first message has already taken its settings.
  ownerChanged,

  /// The chat has no stored copy to edit.
  unavailable,
}

final class OpenWebUiChatSettingsException implements Exception {
  const OpenWebUiChatSettingsException(this.reason);

  final OpenWebUiChatSettingsFailure reason;

  @override
  String toString() => 'OpenWebUiChatSettingsException(${reason.name})';
}

/// Applies one edit to a chat's own params and returns the params now saved.
///
/// [set] writes keys (a null value is an explicit "default"), [remove] makes a
/// key inherit again; every other saved key is left alone. With no
/// [conversation] the edit goes to the draft that seeds the next new chat. For
/// a stored chat it is one transaction that marks the chat dirty and queues
/// the sync, under the chat lock and the database captured when the edit began;
/// a server, account or session change in between aborts without writing.
///
/// A UI that stays open while the user edits passes the [owner] it captured
/// when it opened, so a change made while the form was open is caught too,
/// not only one made while the write was in flight.
Future<Map<String, dynamic>> saveOpenWebUiChatSettings(
  dynamic ref, {
  required Conversation? conversation,
  Map<String, dynamic> set = const <String, dynamic>{},
  Iterable<String> remove = const <String>[],
  ChatMutationOwnerToken? owner,
}) async {
  final token = owner ?? captureChatMutationOwner(ref, conversation);
  if (!token.usesOpenWebUiContext) {
    throw const OpenWebUiChatSettingsException(
      OpenWebUiChatSettingsFailure.notEditable,
    );
  }
  // Another user's shared chat is read-only no matter which UI asked: the
  // overflow menu hides the editor for it, but the reasoning picker and any
  // future caller reach this function directly.
  if (conversation != null &&
      isReadOnlySharedConversation(
        conversation,
        (ref.read(currentUserProvider2) as User?)?.id,
      )) {
    throw const OpenWebUiChatSettingsException(
      OpenWebUiChatSettingsFailure.notEditable,
    );
  }
  final access = await ref.read(
    openWebUiChatSettingsAccessProvider.future,
  ) as OpenWebUiChatSettingsAccess;
  for (final key in <String>{...set.keys, ...remove}) {
    final allowed = key == kChatParamSystem
        ? access.canEditSystemPrompt
        : access.canEditParameters;
    if (!allowed) {
      throw const OpenWebUiChatSettingsException(
        OpenWebUiChatSettingsFailure.permissionDenied,
      );
    }
  }

  bool contextIsCurrent() =>
      identical(_readAppDatabaseOrNull(ref), token.openWebUiDatabase) &&
      identical(_readApiServiceOrNull(ref), token.openWebUiApi) &&
      identical(
        _readOpenWebUiAuthSessionEpoch(ref),
        token.openWebUiAuthSessionEpoch,
      );

  Map<String, dynamic> apply(Map<String, dynamic> base) {
    final next = <String, dynamic>{...base, ...set};
    for (final key in remove) {
      next.remove(key);
    }
    return next;
  }

  if (!contextIsCurrent()) {
    throw const OpenWebUiChatSettingsException(
      OpenWebUiChatSettingsFailure.ownerChanged,
    );
  }

  if (conversation == null) {
    final pending = ref.read(
      pendingOpenWebUiChatSettingsProvider.notifier,
    ) as PendingOpenWebUiChatSettings;
    // A send making the new chat took the draft as it began: an edit now
    // would be dropped when its chat opens.
    if (!chatMutationTokenStillActive(ref, token) || pending.taken) {
      throw const OpenWebUiChatSettingsException(
        OpenWebUiChatSettingsFailure.ownerChanged,
      );
    }
    final draft = apply(
      ref.read(pendingOpenWebUiChatSettingsProvider) as Map<String, dynamic>,
    );
    pending.replace(draft);
    return draft;
  }

  Conversation? openCopy() => _openCopyOf(ref, token);

  final chatId = conversation.id;
  final database = token.openWebUiDatabase;
  Map<String, dynamic>? saved;
  if (database != null) {
    final ChatLocks locks = ref.read(chatLocksProvider);
    final now = ref.read(syncClockProvider).nowEpochSeconds() as int;
    saved = await locks.runExclusive(chatId, () async {
      if (!contextIsCurrent()) {
        throw const OpenWebUiChatSettingsException(
          OpenWebUiChatSettingsFailure.ownerChanged,
        );
      }
      return database.chatsDao.patchChatParamsWithOutbox(
        chatId,
        set: set,
        remove: remove,
        updatedAt: now,
      );
    });
  }
  if (saved == null) {
    // No stored copy: only a temporary chat (kept in memory) may be edited.
    if (!isTemporaryChat(chatId)) {
      throw const OpenWebUiChatSettingsException(
        OpenWebUiChatSettingsFailure.unavailable,
      );
    }
    // Kept nowhere but open: over what it has now, as another save may have
    // ended since [conversation] was read, and not at all once it is gone,
    // was saved to the server, or has another account or client.
    final open = openCopy();
    if (open == null || !contextIsCurrent()) {
      throw const OpenWebUiChatSettingsException(
        OpenWebUiChatSettingsFailure.ownerChanged,
      );
    }
    saved = apply(open.chatParams);
  } else if (database != null && contextIsCurrent()) {
    try {
      unawaited(
        (ref.read(syncEngineProvider.notifier) as SyncEngine)
            .drainNowForDatabase(database)
            .catchError((Object _) {}),
      );
    } catch (_) {
      // The op is durable; the next drain trigger sends it.
    }
  }

  final active = openCopy();
  if (active != null && contextIsCurrent()) {
    final savedParams = saved;
    (ref.read(activeConversationProvider.notifier)
            as ActiveConversationNotifier)
        .set(active.copyWith(chatParams: savedParams));
  }
  return saved;
}

/// The chat [token] names as it is open now, or null when another one is.
Conversation? _openCopyOf(dynamic ref, ChatMutationOwnerToken token) {
  final active = ref.read(activeConversationProvider) as Conversation?;
  return active != null &&
          chatMutationOwnerScopeForConversation(asItsOwners(active)) ==
              token.ownerConversationId
      ? active
      : null;
}

/// The chat (or the draft for the next chat) and the account a reasoning pick
/// was made for. Captured when the picker opens, so a pick that finishes after
/// the user moved to another chat or account is saved on the one it was made
/// for, or not at all.
final class OpenWebUiReasoningPickTarget {
  const OpenWebUiReasoningPickTarget._(this._conversation, this._owner);

  final Conversation? _conversation;
  final ChatMutationOwnerToken _owner;
}

/// Captures the pick target now. A picker UI calls this when it opens and
/// passes the result to [selectReasoningEffortForModel].
OpenWebUiReasoningPickTarget captureOpenWebUiReasoningPickTarget(dynamic ref) {
  final conversation = ref.read(activeConversationProvider) as Conversation?;
  return captureOpenWebUiReasoningPickTargetFor(ref, conversation);
}

/// The pick target for [conversation] (null: the next new chat), for a host
/// that names the chat a picker belongs to instead of reading the one on
/// screen. Captured now, as [captureOpenWebUiReasoningPickTarget].
OpenWebUiReasoningPickTarget captureOpenWebUiReasoningPickTargetFor(
  dynamic ref,
  Conversation? conversation,
) {
  final chat = conversation == null ? null : asItsOwners(conversation);
  return OpenWebUiReasoningPickTarget._(
    chat,
    captureChatMutationOwner(ref, chat),
  );
}

/// After the per-chat settings saved [patch] for [model], records the saved
/// reasoning effort as the model's own pick too.
///
/// A model that does not advertise reasoning effort is sent only its own
/// pick (issue #611), so an effort saved in the settings is recorded as that
/// pick, as a pick in the model selector is saved on the chat. Going back to
/// the user's default removes the pick, so that default applies again; only
/// an explicit Automatic is recorded as one.
///
/// [pickKey] is [localReasoningEffortKeyForModel] as read before the save
/// awaited: nothing is recorded once another server became active. Best
/// effort: the chat keeps the saved value whatever happens here.
Future<void> recordChatSettingsReasoningPick(
  ReasoningEffortReader read, {
  required Model? model,
  required ChatParamsPatch patch,
  required String? pickKey,
}) async {
  final inherits = patch.remove.contains(kChatParamReasoningEffort);
  if (model == null ||
      pickKey == null ||
      !(inherits || patch.set.containsKey(kChatParamReasoningEffort)) ||
      // Another server became active during the save.
      localReasoningEffortKeyForModel(read, model) != pickKey) {
    return;
  }
  final effort = patch.set[kChatParamReasoningEffort];
  try {
    if (inherits) {
      await read(localReasoningEffortsProvider.notifier).set(pickKey, null);
      return;
    }
    await setReasoningEffortForModel(
      read,
      model,
      effort is String ? effort : kAutomaticReasoningEffort,
    );
  } catch (_) {
    // The chat keeps the saved value; the pick is best effort, as the
    // chat write behind a model-selector pick is.
  }
}

/// Whether a pick on [model] is also saved on the chat: only Open WebUI server
/// models are. Direct, Apple and Hermes keep their device-local pick.
bool _reasoningPickIsSavedOnChat(dynamic ref, Model model) =>
    !isHermesModel(model) &&
    (ref.read(directModelRegistryProvider)).resolve(model) == null;

/// The reasoning picker's selection: for an Open WebUI model it is saved on the
/// chat first (see [persistOpenWebUiReasoningPick]), then recorded as the
/// model's own pick. The one entry point every picker UI uses.
///
/// Saving waits; the chat, the account and the model's place in it are taken
/// before that: the chat from [target] when the picker captured one when it
/// opened, otherwise the one open right now.
///
/// Throws when the chat refuses it and goes on sending an effort of its own:
/// nothing is recorded then.
Future<void> selectReasoningEffortForModel(
  dynamic ref,
  Model model,
  String effort, {
  OpenWebUiReasoningPickTarget? target,
}) async {
  if (!_reasoningPickIsSavedOnChat(ref, model)) {
    return setReasoningEffortForModel(ref.read, model, effort);
  }
  final pickTarget = target ?? captureOpenWebUiReasoningPickTarget(ref);
  final pick = acceptedReasoningEffort(ref.read, model, effort);
  final key = localReasoningEffortKeyForModel(ref.read, model);
  final picks =
      ref.read(localReasoningEffortsProvider.notifier) as LocalReasoningEfforts;
  final made = picks.picked();
  await persistOpenWebUiReasoningPick(ref, model, pick, target: pickTarget);
  if (key != null) await picks.setPicked(made, key, pick);
}

/// What the chat or draft of [target] sends its turns with: the stored params,
/// as a send reads them, or the copy in memory of a chat stored nowhere.
Future<Map<String, dynamic>> _paramsSentWith(
  dynamic ref,
  OpenWebUiReasoningPickTarget target,
) async {
  final conversation = target._conversation;
  if (conversation == null) {
    return ref.read(pendingOpenWebUiChatSettingsProvider)
        as Map<String, dynamic>;
  }
  try {
    final stored = await target._owner.openWebUiDatabase?.chatsDao
        .getChatParams(conversation.id);
    if (stored != null) return stored;
  } catch (_) {
    // An unreadable row: the copy in memory stands in.
  }
  return (_openCopyOf(ref, target._owner) ?? conversation).chatParams;
}

/// What a turn through [model] is sent in the chat or draft of [target],
/// whichever chat is open now ([reasoningEffortSent]). Null once that can't be
/// told: another account is in charge, or the draft is gone.
Future<String?> reasoningEffortSentTo(
  dynamic ref,
  Model model,
  OpenWebUiReasoningPickTarget target,
) async {
  if (!_reasoningPickIsSavedOnChat(ref, model)) {
    return reasoningEffortForModel(ref.read, model);
  }
  bool known() => target._conversation == null
      ? chatMutationTokenStillActive(ref, target._owner)
      : _chatMutationAccountIsCurrent(ref, target._owner);
  if (!known()) return null;
  final params = await _paramsSentWith(ref, target);
  if (!known()) return null;
  return reasoningEffortSent(
    model,
    chatParams: params,
    pick: reasoningEffortForModel(ref.read, model),
  );
}

/// An explicit reasoning pick on an Open WebUI model also becomes the target
/// chat's (or the next new chat's) saved override, so it outranks whatever the
/// picker held before and travels to other Open WebUI clients. Direct, Apple
/// and Hermes models keep their device-local pick only. "Automatic" saves an
/// explicit default (null), which the server skips. A failure is thrown only
/// when the chat then sends another effort than the pick.
///
/// [target] is the chat and account the pick was made for; without one it is
/// the chat and account active when this is called.
Future<void> persistOpenWebUiReasoningPick(
  dynamic ref,
  Model model,
  String effort, {
  OpenWebUiReasoningPickTarget? target,
}) async {
  if (!_reasoningPickIsSavedOnChat(ref, model)) return;
  final pickTarget = target ?? captureOpenWebUiReasoningPickTarget(ref);
  final String? value;
  try {
    final normalized = normalizeReasoningEffort(effort);
    value = normalized == kAutomaticReasoningEffort ? null : normalized;
  } on FormatException {
    return;
  }
  try {
    await saveOpenWebUiChatSettings(
      ref,
      conversation: pickTarget._conversation,
      owner: pickTarget._owner,
      set: <String, dynamic>{kChatParamReasoningEffort: value},
    );
  } catch (error) {
    final sent = reasoningEffortSent(
      model,
      chatParams: await _paramsSentWith(ref, pickTarget),
      pick: value ?? kAutomaticReasoningEffort,
    );
    if (sent != (value ?? kAutomaticReasoningEffort)) rethrow;
    // Denied or not stored: the device-local pick still applies.
    if (error is OpenWebUiChatSettingsException) return;
    DebugLogger.warning(
      'reasoning-pick-not-saved',
      scope: 'chat/settings',
      data: {'error': error.runtimeType.toString()},
    );
  }
}

/// Mentions the reasoning effort parameter, as a provider's refusal of it
/// does (issue #779).
final RegExp _reasoningEffortRejectionPattern = RegExp(
  r'reasoning[_\s-]*effort',
  caseSensitive: false,
);

/// Whether [errorText] names the reasoning effort parameter, as a provider's
/// refusal of it does. Alone it never qualifies a retry: unrelated failures
/// can mention the parameter.
bool errorMentionsReasoningEffort(String errorText) =>
    _reasoningEffortRejectionPattern.hasMatch(errorText);

/// Whether [params] save an explicit `reasoning_effort` (not Automatic).
bool _savesReasoningEffortOverride(Map<String, dynamic>? params) {
  final value = params == null ? null : params[kChatParamReasoningEffort];
  return value is String &&
      value.trim().isNotEmpty &&
      value.trim().toLowerCase() != kAutomaticReasoningEffort;
}

/// Whether [params] save a default (Automatic) for `reasoning_effort`, which
/// outranks every model's own pick.
bool _savesReasoningEffortDefault(Map<String, dynamic>? params) =>
    params != null &&
    params.containsKey(kChatParamReasoningEffort) &&
    !_savesReasoningEffortOverride(params);

/// Whether a failed answer of the active chat, failing with [errorText], was
/// refused over a reasoning effort that a retry through [retryModel] would no
/// longer send once it is cleared ([clearReasoningEffortForRetry]): the text
/// names the parameter and the chat or the picker opted in to one for that
/// model ([reasoningEffortOptedIn]).
bool isReasoningEffortRejection(
  dynamic ref, {
  required String errorText,
  required Model? retryModel,
}) =>
    errorMentionsReasoningEffort(errorText) &&
    reasoningEffortOptedIn(
      ref,
      chatParams:
          (ref.read(activeConversationProvider) as Conversation?)?.chatParams,
      model: retryModel,
    );

/// Whether a request through [model] in a chat saving [chatParams] is sent a
/// reasoning effort now: the chat or the picker opted in to one for it.
///
/// An explicitly refusing model never takes the parameter: the request
/// boundary strips it whatever the opt-ins say (issue #779). A model that left
/// the list ([model] null) is unknown, not refusing. A model that does not
/// advertise support is sent only its own pick (issue #611); one that does is
/// sent the chat's saved value over the picker's.
bool reasoningEffortOptedIn(
  dynamic ref, {
  required Map<String, dynamic>? chatParams,
  required Model? model,
}) {
  if (model?.explicitlyRejectsReasoningEffort ?? false) return false;
  final pickerOptIn =
      model != null &&
      !model.advertisesReasoningEffort &&
      !_savesReasoningEffortDefault(chatParams) &&
      reasoningEffortForModel(ref.read, model) != kAutomaticReasoningEffort;
  final chatOptIn =
      (model == null || model.advertisesReasoningEffort) &&
      _savesReasoningEffortOverride(chatParams);
  return pickerOptIn || chatOptIn;
}

/// The model an answer written by [modelId] is retried through: that model
/// as the list has it, or the one selected now when the answer names none or
/// names the selected one. Null when [modelId] names a model that left the
/// list: then only the chat's override can still be cleared.
Model? modelByIdOrSelected(dynamic ref, String? modelId) {
  final selected = ref.read(selectedModelProvider) as Model?;
  if (modelId == null || modelId.isEmpty || selected?.id == modelId) {
    return selected;
  }
  final listed =
      (ref.read(modelsProvider) as AsyncValue<List<Model>>).value ??
      const <Model>[];
  for (final model in listed) {
    if (model.id == modelId) return model;
  }
  return null;
}

/// "Retry without reasoning effort" (issue #779 recovery): clears the picker's
/// pick on [model] and, for an Open WebUI model that advertises reasoning
/// effort, the chat's saved override, and reports whether every clear is
/// confirmed. A model that does not advertise support was sent only its own
/// pick (issue #611), so the chat's value, which may be right for other
/// models, stays. The retry that follows must not
/// resend the value the provider rejected, so unlike
/// [persistOpenWebUiReasoningPick] — which lets a picker keep its local pick
/// when the chat write fails — this writes the override itself and checks the
/// params that came back saved. A null [model] (the failing turn's model left
/// the model list) clears only the chat's override, the one opt-in that
/// outlives a model.
Future<bool> clearReasoningEffortForRetry(dynamic ref, Model? model) async {
  // The chat and account are decided before the first await: opening another
  // chat while the local write is in flight must not send the clear to the
  // newly opened one (same rule selectReasoningEffortForModel follows).
  final pickTarget = captureOpenWebUiReasoningPickTarget(ref);
  bool overrideSaved(Map<String, dynamic>? params) {
    final value = params?[kChatParamReasoningEffort];
    return value is String &&
        value.trim().isNotEmpty &&
        value.trim().toLowerCase() != kAutomaticReasoningEffort;
  }

  // The retry reads the chat's stored params, so that is where a still
  // effective override is looked for.
  Future<bool> chatHoldsOverride() async =>
      overrideSaved(await _paramsSentWith(ref, pickTarget));

  var cleared = true;
  if (model != null) {
    try {
      await setReasoningEffortForModel(
        ref.read,
        model,
        kAutomaticReasoningEffort,
      );
    } catch (_) {
      cleared = false;
    }
    // Direct, Apple and Hermes models carry a device-local pick only; the
    // chat write exists solely for Open WebUI models that were sent the
    // chat's value.
    if (!_reasoningPickIsSavedOnChat(ref, model) ||
        !model.advertisesReasoningEffort) {
      return cleared;
    }
  }
  try {
    final saved = await saveOpenWebUiChatSettings(
      ref,
      conversation: pickTarget._conversation,
      owner: pickTarget._owner,
      set: <String, dynamic>{kChatParamReasoningEffort: null},
    );
    final value = saved[kChatParamReasoningEffort];
    cleared =
        cleared &&
        (value == null ||
            (value is String &&
                (value.trim().isEmpty ||
                    value.trim().toLowerCase() ==
                        kAutomaticReasoningEffort)));
  } on OpenWebUiChatSettingsException catch (error) {
    // A user without parameter rights cannot clear what the chat never
    // saved. With no override in place the denial leaves nothing a retry
    // could resend — only the local pick opted in, and that is already
    // cleared — so the retry is safe. A real override keeps the retry
    // blocked: it would ride out again on the next request.
    cleared =
        cleared &&
        error.reason == OpenWebUiChatSettingsFailure.permissionDenied &&
        !await chatHoldsOverride();
  } catch (error) {
    DebugLogger.warning(
      'reasoning-effort-retry-clear-failed',
      scope: 'chat/settings',
      data: {'error': error.runtimeType.toString()},
    );
    cleared = false;
  }
  return cleared;
}
