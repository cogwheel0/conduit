part of 'chat_providers.dart';

/// The answer [accumulator] has by now, still being written, over the one shown
/// or, while its chat isn't, [seed].
ChatMessage _directAnswerSoFar(
  dynamic ref,
  _DirectConversationOwner owner,
  ChatMessage seed,
  DirectStreamingAccumulator accumulator,
) {
  final shown = _isDirectConversationOwnerActive(ref, owner)
      ? (ref.read(chatMessagesProvider) as List<ChatMessage>)
            .where((message) => message.id == seed.id)
            .firstOrNull
      : null;
  final base = shown ?? seed;
  final tools = accumulator.toolOutput;
  return base.copyWith(
    content: accumulator.render(done: false),
    output: tools.isEmpty ? base.output : tools,
    files: mergeDirectGeneratedImageFiles(
      base.files,
      accumulator.generatedImageFiles,
    ),
    usage: accumulator.usage,
    sources: accumulator.sources,
    metadata: <String, dynamic>{
      ...?base.metadata,
      kDirectMcpApprovalMetadataKey: ?accumulator.mcpApproval,
    },
    isStreaming: true,
  );
}

/// Stores [assistant] and has its chat uploaded: waited for, unless it is one still
/// being written. That is what [soFar] gives under the chat's lock: words taken
/// before the wait could go over newer ones, which another id's lock let by.
Future<void> _persistCompletedDirectAssistant(
  dynamic ref, {
  required _DirectConversationOwner owner,
  required ChatMessage assistant,
  required bool Function() isCurrentGeneration,
  bool retainedRetry = false,
  void Function()? onStored,
  ChatMessage Function()? soFar,
}) async {
  final goesOn = soFar != null;
  // Do not consult the raw-id-only active remap here: it may belong to Hermes
  // or another colliding backend. Stored owners repair inside their database;
  // unstored owners retain their backend-scoped runtime identity.
  final location = owner.location;
  if (location == null || !isCurrentGeneration()) return;
  _requireDirectOwnerAuthSession(ref, owner);
  final ChatDatabaseRepository repository = ref.read(
    chatDatabaseRepositoryProvider,
  );
  final now = ref.read(syncClockProvider).nowEpochSeconds();
  final locks = ref.read(chatLocksProvider) as ChatLocks;
  var persisted = false;
  final resolvedChatId = await persistWithResolvedDirectConversationOwner(
    turnWrite: true,
    locks: locks,
    recordedChatId: owner.conversationId,
    resolveCurrentId: (recordedId) async {
      _requireDirectOwnerAuthSession(ref, owner);
      final resolved = await repository.resolveCurrentChatIdForMessage(
        location,
        recordedChatId: recordedId,
        messageId: assistant.id,
        expectedRole: 'assistant',
      );
      _requireDirectOwnerAuthSession(ref, owner);
      return resolved;
    },
    persist: (currentId) async {
      // This callback executes under the chat lock. A replacement writes its
      // placeholder under the same lock, so this final check either suppresses
      // the stale generation or orders its older write before the replacement.
      if (!isCurrentGeneration()) return;
      _requireDirectOwnerAuthSession(ref, owner);
      if (retainedRetry) {
        // A later turn may already own the tip and be a child of this answer.
        final db = location.database;
        persisted = await db.transaction(() async {
          final stored = await db.messagesDao.getMessage(
            currentId,
            assistant.id,
          );
          if (stored == null || stored.role != 'assistant') return false;
          if (!isCurrentGeneration()) return false;
          _requireDirectOwnerAuthSession(ref, owner);
          final payload = jsonDecode(stored.payload) as Map<String, dynamic>;
          final row = _directMessageRow(
            chatId: currentId,
            message: assistant,
            parentId: stored.parentId,
            childrenIds: const [],
            orderIndex: stored.orderIndex,
          );
          _keepStoredLinks(row.payload, payload);
          final metadata = row.payload['metadata'];
          if (metadata is Map<String, dynamic>) {
            final mirror = payload['metadata'];
            _keepStoredLinks(metadata, mirror is Map ? mirror : const {});
          }
          await repository.persistDirectMessages(
            location,
            chatId: currentId,
            messages: [row],
            updatedAt: now,
          );
          _requireDirectOwnerAuthSession(ref, owner);
          return true;
        });
        return;
      }
      final message = soFar?.call() ?? assistant;
      final row = _directMessageRow(
        chatId: currentId,
        message: message,
        parentId: message.metadata?['parentId']?.toString(),
        childrenIds: const <String>[],
        orderIndex: 0,
      );
      await repository.persistDirectMessages(
        location,
        chatId: currentId,
        messages: <MessageRowData>[row],
        currentMessageId: assistant.id,
        updatedAt: now,
      );
      _requireDirectOwnerAuthSession(ref, owner);
      persisted = true;
    },
  );
  _requireDirectOwnerAuthSession(ref, owner);
  if (!persisted || !isCurrentGeneration()) return;
  owner.conversationId = resolvedChatId;
  onStored?.call();
  if (!goesOn) owner.onAnswerStored?.call();
  if (location.storage != ChatStorageKind.openWebUi) return;
  _requireDirectOwnerAuthSession(ref, owner);
  final upload = _uploadDirectChat(owner, location.database);
  if (goesOn) return unawaited(upload);
  await upload;
  _requireDirectOwnerAuthSession(ref, owner);
}

Future<void> _uploadDirectChat(
  _DirectConversationOwner owner,
  AppDatabase database,
) async {
  try {
    await owner.openWebUiSyncEngine?.drainNowForDatabase(database);
  } catch (error, stackTrace) {
    // The durable row and outbox operation already committed. A later sync
    // trigger can retry; surfacing this as a completion failure would let an
    // outer recovery path overwrite the authoritative accumulator snapshot.
    DebugLogger.error(
      'completion-sync-drain-failed',
      scope: 'direct-connections/chat',
      error: error,
      stackTrace: stackTrace,
      data: {'conversationId': owner.conversationId},
    );
  }
}

/// A pulled message can omit either link, especially in the metadata mirror.
void _keepStoredLinks(Map<String, dynamic> target, Map stored) {
  for (final key in const ['parentId', 'childrenIds']) {
    if (stored.containsKey(key)) {
      target[key] = stored[key];
    } else {
      target.remove(key);
    }
  }
}
