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

/// What the signed-in user may edit on a chat. Fails closed: an unreadable
/// permission set grants nothing, while a permission the server simply does not
/// report follows the web client's default (allowed).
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
        return OpenWebUiChatSettingsAccess.denied;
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
/// host names rather than the one on screen: [model] is the chat's model,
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
  if (model == null || isHermesModel(model) || isLibreChatModel(model)) {
    return OpenWebUiChatSettingsMenuEntry.none;
  }
  final binding = read(directModelRegistryProvider).resolve(model);
  if (binding != null && binding.source != DirectModelSource.openWebUi) {
    return OpenWebUiChatSettingsMenuEntry.none;
  }
  if (read(apiServiceProvider) == null) {
    return OpenWebUiChatSettingsMenuEntry.none;
  }

  if (conversation != null) {
    final isOpenWebUiChat =
        chatMutationOwnerScopeForConversation(conversation) ==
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

/// The settings of the signed-in account as last read, in memory, and the one
/// read of them the turns share.
///
/// A turn goes by the copy when the server is slow or away, so it never goes
/// out without what the account has set. The copy is whole: it holds the keys
/// of the account's own tool servers, so it is never stored. It belongs to one
/// account and sign-in ([openWebUiSettingsOwnerKey]) and counts for an hour;
/// Open WebUI's own page goes by its copy for as long as it is open.
final class OpenWebUiUserSettingsCache {
  static const Duration _counts = Duration(hours: 1);

  /// How long after its read an answer still serves another turn, so that a
  /// message reads once for being stored and sent.
  static const Duration _shared = Duration(seconds: 5);

  Object? _owner;
  Map<String, dynamic>? _settings;
  DateTime _readAt = DateTime(0);
  _SettingsRead? _last;

  /// Counts the saves as each begins and ends: what a read gives that one of
  /// them overlapped may be from before it.
  int _saves = 0;

  /// The copy, while it counts.
  Map<String, dynamic>? copyFor(Object? ownerKey) =>
      ownerKey != null &&
          _owner == ownerKey &&
          clock.now().difference(_readAt).abs() <= _counts
      ? _settings
      : null;

  OpenWebUiGlobalSettings? recall(Object ownerKey) =>
      switch (copyFor(ownerKey)) {
        final settings? => _globalsIn(settings),
        null => null,
      };

  void remember(Object ownerKey, Map<String, dynamic> settings) {
    _owner = ownerKey;
    _settings = settings;
    _readAt = clock.now();
  }

  /// A save of [ownerKey]'s settings begins. The result is called once it is
  /// through, with the account's own settings as stored, or null when nobody
  /// knows whether they were. A copy takes what that proves, over the server's
  /// defaults it holds. What it doesn't is not made up: the copy goes when a
  /// setting was taken away, as the server's default may be in effect now, and
  /// the account's own settings never make a copy by themselves.
  void Function(Map<String, dynamic>? own) saving(Object? ownerKey) {
    _saves++;
    return (own) {
      _saves++;
      if (own != null && (ownerKey == null || _owner != ownerKey)) return;
      final (kept, stored) = (_settings?['ui'], own?['ui']);
      final ui = {if (kept is Map) ...kept, if (stored is Map) ...stored};
      final takenAway =
          kept is Map && ui.keys.any((k) => ui[k] == null && kept[k] != null);
      if (own == null || takenAway) {
        _owner = _settings = null;
      } else {
        _settings = {...own, 'ui': ui};
      }
    };
  }

  /// The settings a turn of [ownerKey] goes by, or null when they can't be
  /// had: from the read under way, or a new one ([_SettingsRead]).
  ///
  /// Waits 10 seconds at most, or 3 with a copy to go by; both count from the
  /// start of the read, so a second turn does not wait again for a server that
  /// hangs. Once those 10 are up the read serves no other turn: a Retry asks
  /// anew. [fresh] takes no copy and no read that has ended, [brief] (a message
  /// being stored) waits 3 seconds without a copy too, on a read no older.
  Future<Map<String, dynamic>?> read(
    Object? ownerKey, {
    required Future<Map<String, dynamic>> Function() first,
    required Future<Map<String, dynamic>> Function() again,
    required bool Function() current,
    bool fresh = false,
    bool brief = false,
  }) async {
    final last = _last;
    Map<String, dynamic>? copy() => fresh ? null : copyFor(ownerKey);
    final read =
        last != null &&
            !(brief && copy() == null && last.isSlow) &&
            ownerKey != null &&
            last.owner == ownerKey &&
            last.saves == _saves &&
            last.serves(fresh ? null : _shared)
        ? last
        : _last = _SettingsRead(ownerKey, _saves, first, again, (read) {
            if (ownerKey != null && read.saves == _saves && current()) {
              remember(ownerKey, read.answer!);
            }
          });
    final short = brief || copy() != null;
    await Future.any([read.ended, short ? read.slow : read.late]);
    return read.answer ?? copy();
  }
}

/// One read of an account's settings. An error that comes back at once is
/// tried once more; a time-out is not, and the read is left to end by itself.
final class _SettingsRead {
  _SettingsRead(
    this.owner,
    this.saves,
    Future<Map<String, dynamic>> Function() first,
    Future<Map<String, dynamic>> Function() again,
    void Function(_SettingsRead read) onAnswer,
  ) {
    unawaited(_run(first, again, onAnswer));
  }

  final Object? owner;
  final int saves;
  Map<String, dynamic>? answer;
  DateTime? _endedAt;

  final _ended = Completer<void>();
  final _slow = Completer<void>();
  final _late = Completer<void>();
  Future<void> get ended => _ended.future;
  Future<void> get slow => _slow.future;
  Future<void> get late => _late.future;

  bool get isSlow => _endedAt == null && _slow.isCompleted;

  /// Whether it serves another turn: until it is late, or [shared] since.
  bool serves(Duration? shared) => switch (_endedAt) {
    null => !_late.isCompleted,
    final at =>
      answer != null &&
          shared != null &&
          clock.now().difference(at).abs() <= shared,
  };

  Future<void> _run(
    Future<Map<String, dynamic>> Function() first,
    Future<Map<String, dynamic>> Function() again,
    void Function(_SettingsRead read) onAnswer,
  ) async {
    final timers = [
      Timer(const Duration(seconds: 3), _slow.complete),
      Timer(const Duration(seconds: 10), _late.complete),
    ];
    var retry = false;
    Future<Map<String, dynamic>?> attempt(
      Future<Map<String, dynamic>> Function() read,
    ) async {
      try {
        return await read();
      } catch (error) {
        if (_saysThereAreNone(error)) return const {};
        retry = !_timedOut(error);
        return null;
      }
    }

    answer = await attempt(first);
    if (answer == null && retry) answer = await attempt(again);
    for (final timer in timers) {
      timer.cancel();
    }
    _endedAt = clock.now();
    if (answer != null) {
      onAnswer(this);
    } else {
      DebugLogger.warning('user-settings-unread', scope: 'chat/providers');
    }
    _ended.complete();
  }

  static bool _timedOut(Object error) =>
      error is DioException &&
      const {
        DioExceptionType.connectionTimeout,
        DioExceptionType.sendTimeout,
        DioExceptionType.receiveTimeout,
      }.contains(error.type);

  /// Whether the server answered that it keeps no such settings, as an old or
  /// a forked one may: then there is nothing to miss. An HTML page is a proxy
  /// speaking, not the server.
  static bool _saysThereAreNone(Object error) {
    final response = error is DioException ? error.response : null;
    if (response?.statusCode != 404 && response?.statusCode != 405) {
      return false;
    }
    final type = response?.headers.value(Headers.contentTypeHeader) ?? '';
    return !type.toLowerCase().contains('html');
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
      final (asked, saves) = (owner(sender), cache._saves);
      if (asked == null) return null;
      return (settings) {
        if (cache._saves == saves && owner(sender) == asked) {
          cache.remember(asked, settings);
        }
      };
    }
    ..onUserSettingsSave = (sender) => cache.saving(owner(sender));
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
  final settings = await cache.read(
    ownerKey,
    first: read,
    again: read,
    current: () => openWebUiSettingsOwnerKey(account, api) == ownerKey,
    brief: true,
  );
  return settings == null ? null : _globalsIn(settings);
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
    saved = apply(conversation.chatParams);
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

  final active = ref.read(activeConversationProvider) as Conversation?;
  if (active != null &&
      contextIsCurrent() &&
      chatMutationOwnerScopeForConversation(active) ==
          token.ownerConversationId) {
    final savedParams = saved;
    (ref.read(activeConversationProvider.notifier)
            as ActiveConversationNotifier)
        .set(active.copyWith(chatParams: savedParams));
  }
  return saved;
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
) => OpenWebUiReasoningPickTarget._(
  conversation,
  captureChatMutationOwner(ref, conversation),
);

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

/// The reasoning picker's selection: records the per-model pick, then, for an
/// Open WebUI model, saves it on the chat too (see
/// [persistOpenWebUiReasoningPick]). The one entry point every picker UI uses.
///
/// Recording the pick awaits local storage; the chat it is saved on is decided
/// before that await, from [target] when the picker captured one when it
/// opened, otherwise from the chat and account active right now.
Future<void> selectReasoningEffortForModel(
  dynamic ref,
  Model model,
  String effort, {
  OpenWebUiReasoningPickTarget? target,
}) async {
  final pickTarget = target ?? captureOpenWebUiReasoningPickTarget(ref);
  final savedOnChat = _reasoningPickIsSavedOnChat(ref, model);
  await setReasoningEffortForModel(ref.read, model, effort);
  if (savedOnChat) {
    await persistOpenWebUiReasoningPick(ref, model, effort, target: pickTarget);
  }
}

/// An explicit reasoning pick on an Open WebUI model also becomes the target
/// chat's (or the next new chat's) saved override, so it outranks whatever the
/// picker held before and travels to other Open WebUI clients. Direct, Apple
/// and Hermes models keep their device-local pick only. "Automatic" saves an
/// explicit default (null), which the server skips. A failure here never
/// undoes the pick itself.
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
  } on OpenWebUiChatSettingsException {
    // Denied or not stored: the device-local pick still applies.
  } catch (error) {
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

  Future<bool> chatHoldsOverride() async {
    // The retry reads the chat's stored params, so that is where a still
    // effective override is looked for; the draft and the on-screen copy
    // stand in when there is no row to read.
    final conversation = pickTarget._conversation;
    if (conversation == null) {
      return overrideSaved(
        ref.read(pendingOpenWebUiChatSettingsProvider) as Map<String, dynamic>,
      );
    }
    Map<String, dynamic>? stored;
    try {
      stored = await _readAppDatabaseOrNull(
        ref,
      )?.chatsDao.getChatParams(conversation.id);
    } catch (_) {
      stored = null;
    }
    return overrideSaved(stored ?? conversation.chatParams);
  }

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
