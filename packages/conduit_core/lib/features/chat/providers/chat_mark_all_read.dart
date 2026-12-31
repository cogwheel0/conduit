part of 'chat_providers.dart';

/// A Mark All as Read that its server has not answered: whose it is, and what it
/// reads in [chats]. Each press is one of its own.
final class AllReadAsked {
  AllReadAsked({
    required this.accountId,
    required this.chats,
    required this.boundary,
  });

  final String? accountId;
  final ChatsDao chats;
  final AllReadBoundary boundary;

  /// Whether this reads [conversation] as it is. News since the press count, and
  /// so does what this device asked for since.
  bool reads(Conversation conversation) {
    if (isDirectLocalConversation(conversation) ||
        isLibreChatConversation(conversation)) {
      return false;
    }
    final seen = boundary.chats[conversation.id];
    return seen != null &&
        conversation.updatedAt.millisecondsSinceEpoch ~/ 1000 <= seen.through &&
        !chats.readStateAskedSince(conversation.id, boundary.began);
  }
}

final unansweredAllReadsProvider =
    NotifierProvider<UnansweredAllReads, List<AllReadAsked>>(
      UnansweredAllReads.new,
    );

/// Shows chats as read from the press on. Nothing of it is stored before the
/// server took it, and a chat keeps the read that is stored: only its dot asks
/// here ([reads]).
class UnansweredAllReads extends Notifier<List<AllReadAsked>> {
  @override
  List<AllReadAsked> build() => const [];

  /// Shows [asked] until the function it returns is called.
  void Function() show(AllReadAsked asked) {
    state = [...state, asked];
    return () {
      if (!ref.mounted) return;
      state = [
        for (final other in state)
          if (!identical(other, asked)) other,
      ];
    };
  }

  /// Whether [conversation] shows as read though it is stored unread.
  bool reads(Conversation conversation) {
    if (state.isEmpty) return false;
    final accountId = ref.read(settledActiveAccountIdProvider);
    return state.any(
      (asked) => asked.accountId == accountId && asked.reads(conversation),
    );
  }
}

/// Mark All as Read for the account in charge, as Open WebUI's chat list
/// menu does: its active chats read, each through its own date. The
/// boundary is taken before the server is asked, so the device's own write
/// does not read news stored meanwhile (whether that news ends read follows
/// the server), and a mark of unread made meanwhile stays
/// ([ChatsDao.markAllRead]).
/// Open WebUI's server reads its own first (`POST /api/v1/chats/read`); until it
/// answers they only show as read ([UnansweredAllReads]), and a refused one
/// marks nothing here. A LibreChat account's chats and
/// on-device chats keep their read state here alone.
///
/// The system is asked for its notifications at the press, before any wait.
/// The boundary and the reads never wait for that list, only the clear does:
/// a slow one neither reads what arrives meanwhile nor holds up the account's
/// order.
///
/// With an Open WebUI account in charge it is that account's alone: it waits
/// for a client on its way ([OpenWebUiAccountHold]), and fails, with nothing
/// marked, when none comes. It keeps its place among the account's changes of
/// read state from the press ([_inReadStateOrder]).
Future<void> markAllConversationsRead(dynamic ref) async {
  final accountId = _readProvider(ref, settledActiveAccountIdProvider);
  if (_libreChatInCharge(ref)) {
    final db = _readProvider(ref, libreChatDatabaseProvider);
    if (db == null) throw StateError('No chat database for this account.');
    await db.chatsDao.markAllRead(await db.chatsDao.allReadBoundary());
    return;
  }
  final shown = notificationsDeliveredNow(ref);
  if (openWebUiAccountGone(ref)) {
    return _markOnDeviceRead(ref, accountId, shown);
  }
  final session = _readProvider(ref, openWebUiAuthSessionEpochProvider);
  final parked = _openWebUiParked;
  try {
    await _inReadStateOrder(
      ref,
      (account, turn) => _markAccountRead(ref, account, accountId, turn, shown),
    );
  } on OpenWebUiAccountChangedException {
    // Pressed before it was known that there is no account. One that was
    // signed out of or made way for another meanwhile is not that: a switch to
    // LibreChat parks Open WebUI before it puts LibreChat in charge.
    if (accountId != null ||
        !openWebUiAccountGone(ref) ||
        _libreChatInCharge(ref) ||
        parked != _openWebUiParked ||
        !identical(
          session,
          _readProvider(ref, openWebUiAuthSessionEpochProvider),
        )) {
      rethrow;
    }
    await _markOnDeviceRead(ref, accountId, shown);
  }
}

bool get _openWebUiParked =>
    PreferencesStore.getBool(PreferenceKeys.openWebUiParked) ?? false;

Future<void> _markOnDeviceRead(
  dynamic ref,
  String? accountId,
  Future<List<DeliveredNotification>> shown,
) async {
  final db = _readProvider(ref, directLocalDatabaseProvider);
  final boundary = await db.chatsDao.allReadBoundary();
  final read = await db.chatsDao.markAllRead(boundary);
  _clearAllRead(ref, read, ChatStorageKind.directLocal, accountId, shown);
}

Future<void> _markAccountRead(
  dynamic ref,
  OpenWebUiAccountHold account,
  String? accountId,
  Future<void> turn,
  Future<List<DeliveredNotification>> shown,
) async {
  final db = account.database;
  if (db == null) throw StateError('No chat database for this account.');
  // The account's own chats only, as the server reads them: with no
  // signed-in user known yet (a session still loading), nothing is asked.
  final ownerId = _readProvider(ref, currentUserProvider2)?.id;
  if (ownerId == null) {
    throw StateError('No signed-in user for this account yet.');
  }
  final boundary = await db.chatsDao.allReadBoundary(ownerId: ownerId);
  final asked = AllReadAsked(
    accountId: accountId,
    chats: db.chatsDao,
    boundary: boundary,
  );
  final UnansweredAllReads all = _readProvider(
    ref,
    unansweredAllReadsProvider.notifier,
  );
  final answered = all.show(asked);
  try {
    await turn;
    await account.send((api) => api.markAllConversationsRead());
    if (!account.mayStore) return;
    final read = await db.chatsDao.markAllRead(boundary);
    // The list can be another account's by now, with a chat of the same id.
    final owner = account.accountId ?? accountId;
    final list = _readProvider(ref, conversationsProvider.notifier);
    final rows = _readProvider(ref, conversationsProvider).asData?.value;
    if (owner == null
        ? account.isCurrent
        : rows != null && list.openWebUiAccountOf(rows) == owner) {
      list.showStoredReads(
        (chat) => read.contains(chat.id) && asked.reads(chat),
      );
    }
    _clearAllRead(ref, read, ChatStorageKind.openWebUi, accountId, shown);
  } finally {
    answered();
  }
}

/// Whether Mark All as Read's [error] may pass if asked again: the server
/// could not be reached, did not answer in time, or failed (5xx).
bool markAllConversationsReadRetryable(Object error) {
  if (error is! DioException) return false;
  final status = error.response?.statusCode;
  return status == null || status >= 500;
}

/// Once Mark All as Read is stored, the chats it read lose the notifications
/// they had when it began ([shown]), in the account it was asked for. A chat
/// it skipped keeps them. A LibreChat account's have none to lose.
void _clearAllRead(
  dynamic ref,
  Iterable<String> chatIds,
  ChatStorageKind storage,
  String? accountId,
  Future<List<DeliveredNotification>> shown,
) => clearReadChatThreads(
  ref,
  [
    for (final id in chatIds)
      ChatStorageIdentity(rawId: id, storage: storage).scopedId,
  ],
  accountId,
  among: shown,
);
