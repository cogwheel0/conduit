part of 'drafts_service.dart';

/// The message boxes of channels and of their threads, kept where the phones keep
/// them ([channelDraftContext]).
extension _ChannelBoxes on DraftsService {
  Future<Draft> _getOfChannel(DraftRef ref, String channelId) =>
      _inChannel(channelId, ref.threadId, ref.account, (
        box,
        store,
        sameAccount,
      ) async {
        final stored = await store.readAll(box.scope, box.chatId);
        final answers = ref.threadId == null
            ? await _container.read(channelDraftsProvider).answered(channelId)
            : null;
        sameAccount();
        final mentions = DraftMentions.of(stored.items, stored.text);
        return Draft(
          text: stored.text,
          mentions: mentions.isEmpty ? null : mentions,
          answers: answers == null
              ? null
              : DraftAnswerDto(
                  id: answers.id,
                  name: answers.user?.name ?? '',
                  text: answers.content,
                ),
        );
      });

  Future<Draft> _saveOfChannel(DraftSave request, String channelId) =>
      _inChannel(channelId, request.threadId, request.account, (
        box,
        store,
        sameAccount,
      ) async {
        final DraftSave(:text, :answers, :threadId) = request;
        if (text == null) return const Draft();
        try {
          await _saveWords(
            box,
            text,
            request.mentions ?? const [],
            const [],
            null,
            along: threadId != null
                ? null
                : (drafts) => ChannelDrafts.storeAnswer(
                    drafts,
                    channelId,
                    answers == null
                        ? null
                        : ChannelMessage(
                            id: answers.id,
                            channelId: channelId,
                            content: answers.text,
                            user: ChannelMessageUser(id: '', name: answers.name),
                          ),
                  ),
          );
        } on StateError {
          // Its storage closes: the account is being left.
          return Draft(text: text, stored: false);
        }
        return Draft(text: text);
      });

  /// Runs [work] on the box of [channelId], or of its thread [threadId], once the
  /// storage of the account in use is open: that is [account], if one is named, to
  /// the end.
  Future<Draft> _inChannel(
    String channelId,
    String? threadId,
    String? account,
    Future<Draft> Function(
      ComposerDraftContext box,
      ComposerDraftStore store,
      void Function() sameAccount,
    )
    work,
  ) async {
    final (box, its) = await _inTime((inTime) async {
      final asked = _account();
      await _signInSettled(inTime);
      final settled = _checkAccount(asked, settling: true);
      await inTime(accountStoreForRead(_container) ?? Future<void>.value());
      final its = _checkAccount(settled);
      if (account != null && its.id != account) {
        throw const RpcError(
          code: ConduitErrorCodes.sessionExpired,
          debugMessage: 'the channel is of another account',
        );
      }
      final box = channelDraftContext(
        _container.read,
        channelId: channelId,
        threadId: threadId,
      );
      if (box.store == null) {
        if (_storageToCome()) throw DraftsService._notOpenYet;
        _checkStorage(its);
      }
      return (box, its);
    });
    final store = box.store;
    if (store == null) return const Draft(stored: false);
    return work(box, store, () => _checkAccount(its));
  }
}
