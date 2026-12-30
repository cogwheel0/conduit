part of 'chat_draft_queue.dart';

/// Whether what waits in a queue outlives its chat's account being left: not
/// in a chat scope, which goes with the account, and its queue with it.
final queueOutlivesAccountProvider = Provider<bool>((_) => true);

/// A chat that something may wait in later, with whose it is now.
typedef QueuedChat = ({
  String chatId,
  ChatDraftQueueChat kind,
  Object? account,
  Object? person,
  ChatMutationOwnerToken owner,
  bool temporary,
});

QueuedChat queuedChatOf(dynamic ref, Conversation chat) {
  final kind = _chatOf(chat);
  return (
    chatId: chat.id,
    kind: kind,
    account: chatDraftQueueAccount(ref.read, kind),
    person: _personOf(ref.read, kind),
    owner: captureChatMutationOwner(ref, chat),
    temporary: _temporary(ref.read, chat, kind) || _othersChat(ref.read, chat),
  );
}

/// Who is signed in where, for a [kind] chat whose account is another one with
/// each sign-in; null for the others, and while it is not known.
Object? _personOf(dynamic read, ChatDraftQueueChat kind) {
  if (kind != ChatDraftQueueChat.openWebUi) return null;
  final server = read(apiServiceProvider);
  final user = read(currentUserProvider2)?.id;
  return server is ApiService && user != null
      ? (server.serverConfig.id, user)
      : null;
}

/// What becomes of the queues whose account is left.
mixin _QueuesLeft on Notifier<List<ChatDraftQueue>> {
  /// The queues whose account is left: they go only once the user asks for it.
  final Set<String> _left = <String>{};

  /// By their queue, the batches on their way that nothing has stored yet.
  final Map<String, ChatSendPlaceholderHandle> _onTheirWay = {};

  /// Those of [_onTheirWay], each done once it is known what became of it.
  final Map<String, Completer<void>> _settled = {};

  Map<String, String> get _movedChats;
  ChatDraftQueue? get _active;
  void _scheduleDrain();
  void _drop(bool Function(ChatDraftQueue queue) gone);
  void _commit(String queueId, List<String> draftIds);
  void _replace(String queueId, ChatDraftQueue Function(ChatDraftQueue) edit);

  /// The account is about to be left, and its answers stopped for that: what
  /// waits for them does not follow.
  void leaveAccount() {
    // Its answer runs on through the change.
    final stays =
        chatOwnerOf(ref.read(activeConversationProvider)) == ChatOwner.device;
    final active = stays ? null : _active?.id;
    for (final queue in state) {
      if (queue.id == active ||
          queue.kind == ChatDraftQueueChat.openWebUi ||
          queue.kind == ChatDraftQueueChat.libreChat) {
        _leave(queue.id);
      }
    }
    _scheduleDrain();
  }

  void _leave(String queueId) {
    _left.add(queueId);
    _onTheirWay[queueId]?.withdraw();
  }

  /// The account is about to be left ([leaveAccount]): [keep] stores what waits
  /// in each of its chats, which then waits no more if that says yes. A temporary
  /// chat's can't be stored, nor another person's, whose goes once the account
  /// is left ([_dropLeftShared]). A batch that can't be taken back any more, as
  /// it is being written, is waited for, [atMost] that long. When [keep] throws,
  /// the account stays, and what is left waits as it did before: the answer does
  /// that where the account stays for another reason.
  Future<void Function()> keepAll(
    Future<bool> Function(ChatDraftQueue queue, List<FileUploadState> files)
    keep, {
    Duration atMost = const Duration(seconds: 3),
  }) async {
    final left = {..._left};
    final refused = {
      for (final queue in state)
        if (queue.admissionFailed) queue.id,
    };
    leaveAccount();
    void stay() {
      if (!ref.mounted) return;
      for (final id in _left.difference(left)) {
        _left.remove(id);
        if (refused.contains(id)) continue;
        _replace(id, (queue) => queue._copyWith(admissionFailed: false));
      }
      _scheduleDrain();
    }

    try {
      await _keepLeft(keep, atMost);
    } catch (_) {
      stay();
      rethrow;
    }
    return stay;
  }

  Future<void> _keepLeft(
    Future<bool> Function(ChatDraftQueue queue, List<FileUploadState> files)
    keep,
    Duration atMost,
  ) async {
    for (final id in [..._left]) {
      final onItsWay = _onTheirWay[id];
      if (onItsWay != null && !onItsWay.withdraw()) {
        await _settled[id]?.future.timeout(atMost, onTimeout: () {});
        if (!ref.mounted) return;
        if (_onTheirWay.containsKey(id)) continue;
      }
      final queue = state.where((queue) => queue.id == id).firstOrNull;
      if (queue == null ||
          queue.goesWithAccount ||
          queue.kind != ChatDraftQueueChat.openWebUi &&
              queue.kind != ChatDraftQueueChat.libreChat ||
          queue.account != chatDraftQueueAccount(ref.read, queue.kind)) {
        continue;
      }
      final held = ref.read(queuedDraftAttachmentsProvider);
      final kept = await keep(queue, [
        for (final draft in queue.drafts)
          for (final file in chatDraftFiles(queue, draft, held)) ?file?.upload,
      ]);
      if (kept) _commit(id, [for (final draft in queue.drafts) draft.id]);
    }
  }

  /// [texts], which [chat] did not get before its account was left, wait there
  /// behind what waits already, until the user asks for them. False where
  /// nothing can wait: a temporary chat ends with its account.
  bool waitIn(QueuedChat chat, List<String> texts) {
    if (!ref.mounted || chat.temporary) return false;
    var chatId = chat.chatId;
    while (_movedChats.containsKey(chatId)) {
      chatId = _movedChats[chatId]!;
    }
    final drafts = [
      for (final text in texts)
        QueuedChatDraft(id: const Uuid().v4(), text: text),
    ];
    final there = state
        .where(
          (queue) =>
              queue.chatId == chatId &&
              queue.kind == chat.kind &&
              (queue.account == chat.account ||
                  chat.person != null && queue.person == chat.person),
        )
        .firstOrNull;
    if (there == null) {
      final id = const Uuid().v4();
      state = [
        ...state,
        ChatDraftQueue._(
          id: id,
          chatId: chatId,
          database: chat.owner.openWebUiDatabase,
          api: chat.owner.openWebUiApi,
          authSessionEpoch: chat.owner.openWebUiAuthSessionEpoch,
          drafts: drafts,
          kind: chat.kind,
          account: chat.account,
          person: chat.person,
        ),
      ];
      _leave(id);
    } else {
      _replace(
        there.id,
        (queue) => queue._copyWith(drafts: [...queue.drafts, ...drafts]),
      );
      _leave(there.id);
    }
    _scheduleDrain();
    return true;
  }

  /// Every account is signed out of: what waits in their chats goes, and does
  /// not come back with one that is signed in to again.
  void forgetAccounts() {
    for (final queue in [...state]) {
      if (queue.kind == ChatDraftQueueChat.openWebUi ||
          queue.kind == ChatDraftQueueChat.libreChat) {
        _commit(queue.id, [for (final draft in queue.drafts) draft.id]);
      }
    }
  }

  /// A sign-out of everything was given up: what waits comes back after all.
  void accountsStay() => _scheduleDrain();

  /// Whose session had ended, and who has signed in there again, has what
  /// waited: it goes once they ask for it.
  void _comeBack() {
    if (ref.read(fullSignOutsProvider).isUnderWay) return;
    const kind = ChatDraftQueueChat.openWebUi;
    final person = _personOf(ref.read, kind);
    if (person == null || ref.read(appDatabaseProvider) == null) return;
    final account = chatDraftQueueAccount(ref.read, kind);
    for (final queue in state) {
      if (queue.person != person ||
          queue.account == account ||
          queue.temporary ||
          queue.phase != ChatDraftQueuePhase.idle) {
        continue;
      }
      _left.add(queue.id);
      _replace(
        queue.id,
        (queue) => queue._copyWith(
          owner: (
            kind: kind,
            account: account,
            token: captureChatMutationOwner(ref, null),
          ),
          admissionFailed: true,
          refusal: () => null,
        ),
      );
    }
  }

  /// Another account has the chats now, so what waits in other people's goes.
  /// One not known yet is no other: a session that ended can come back.
  void _dropLeftShared() {
    final elsewhere =
        ref.read(primaryAccountKindProvider) != PrimaryAccountKind.openWebUi;
    final server = ref.read(apiServiceProvider)?.serverConfig.id;
    final user = ref.read(currentUserProvider2)?.id;
    _drop(
      (queue) =>
          queue.othersChat &&
          switch (queue.person) {
            (final String itsServer, final String itsUser) =>
              elsewhere ||
                  server != null && server != itsServer ||
                  user != null && user != itsUser,
            _ => false,
          },
    );
  }

  /// Another account has the chats now. One not known yet is no other.
  void _leaveLibreChat() {
    final other =
        ref.read(primaryAccountKindProvider) != PrimaryAccountKind.libreChat;
    final account = ref.read(activeLibreChatAccountProvider)?.id;
    if (!other && account == null) return;
    for (final queue in state) {
      if (queue.kind == ChatDraftQueueChat.libreChat &&
          (other || queue.account != account)) {
        _leave(queue.id);
      }
    }
  }

  void _isSettled(String queueId) {
    _onTheirWay.remove(queueId);
    _settled.remove(queueId)?.complete();
  }
}
