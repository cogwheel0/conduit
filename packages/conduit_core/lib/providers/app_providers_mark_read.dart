part of 'app_providers.dart';

/// Marks [conversationId] read up to [readAt] (or now). Completes once the
/// read is stored on this device: true, or false when it could not be
/// (logged). Never throws, so a caller may leave it unawaited.
///
/// [explicit] is the user's own Mark as Read: it also ends a hold on the
/// chat for the server's text not stored here yet, which the reads the app
/// makes itself (opening or leaving a chat, [ShownChats]) leave in place.
Future<bool> markConversationRead(
  dynamic ref,
  String? conversationId, {
  DateTime? readAt,
  bool explicit = false,
}) async {
  final scopedId = conversationId?.trim();
  if (scopedId == null || scopedId.isEmpty) {
    return true;
  }
  final identity = ChatStorageIdentity.parse(scopedId);
  final id = identity.rawId;
  if (isChatIdOnlyHere(id)) {
    return true;
  }

  final timestamp = readAt ?? DateTime.now();
  final accountId = ref.read(settledActiveAccountIdProvider) as String?;
  Conversation? targetConversation;
  var resolvedSelectionId = scopedId;
  Future<void>? stored;
  Object? failure;
  StackTrace? failureStack;
  try {
    final conversations = (ref.read(
      conversationsProvider,
    ) as AsyncValue<List<Conversation>>).asData?.value;
    if (conversations != null) {
      final index = _conversationIndexForSelection(conversations, scopedId);
      if (index >= 0) {
        targetConversation = conversations[index];
        resolvedSelectionId = conversationScopedId(targetConversation);
      }
    }
    stored =
        ref
                .read(conversationsProvider.notifier)
                .markConversationRead(
                  resolvedSelectionId,
                  timestamp,
                  explicit: explicit,
                )
            as Future<void>;
  } catch (error, stackTrace) {
    failure = error;
    failureStack = stackTrace;
  }

  try {
    final active = ref.read(activeConversationProvider) as Conversation?;
    if (active != null &&
        (targetConversation != null
            ? isSameStoredConversation(active, targetConversation)
            : conversationMatchesScopedId(active, resolvedSelectionId))) {
      targetConversation ??= active;
      final current = active.lastReadAt;
      if (current == null || timestamp.isAfter(current)) {
        ref
            .read(activeConversationProvider.notifier)
            .set(active.copyWith(lastReadAt: timestamp));
      }
    }
  } catch (_) {}

  final onServer =
      !isDirectLocalConversation(targetConversation) &&
      !isLibreChatConversation(targetConversation) &&
      identity.storage != ChatStorageKind.directLocal &&
      identity.storage != ChatStorageKind.libreChat &&
      !(identity.storage == null && id.startsWith('direct-local:'));
  if (onServer) {
    try {
      ref.read(socketServiceProvider)?.emit('events:chat', {
        'chat_id': id,
        'data': {'type': 'last_read_at'},
      });
    } catch (_) {}
  }
  if (stored != null) {
    try {
      await stored;
    } catch (error, stackTrace) {
      failure = error;
      failureStack = stackTrace;
    }
  }
  if (failure == null) {
    // Stored: what it covers no longer needs its notifications.
    if (explicit) clearReadChatThreads(ref, [resolvedSelectionId], accountId);
    if (explicit && onServer) {
      unawaited(_pullTextMarkedRead(ref, resolvedSelectionId, id));
    }
    return true;
  }
  DebugLogger.error(
    'read-mark-failed',
    scope: 'conversations',
    error: failure,
    stackTrace: failureStack,
    data: {'id': id},
  );
  return false;
}

/// After the user's own Mark as Read of [scopedId], a chat whose server text
/// that read covers isn't stored here yet is pulled at once: the text shows,
/// and a later save made here goes over it.
Future<void> _pullTextMarkedRead(
  dynamic ref,
  String scopedId,
  String rawId,
) async {
  try {
    final conversations =
        ref.read(conversationsProvider.notifier) as Conversations;
    final db = conversations._readDatabaseOf(scopedId);
    if (db == null) return;
    if ((await db.chatsDao.getChat(rawId))?.heldTextAt == null) return;
    // The engine pulls into the signed-in account's database only.
    if (!identical(ref.read(appDatabaseProvider), db)) return;
    await ref.read(syncEngineProvider.notifier).pullChatNow(rawId);
  } catch (error) {
    DebugLogger.warning(
      'marked-read-pull-failed',
      scope: 'conversations',
      data: {'id': rawId, 'error': '$error'},
    );
  }
}
