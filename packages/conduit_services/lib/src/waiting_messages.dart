import 'package:conduit_core/features/chat/services/chat_draft_queue.dart';
import 'package:conduit_core/providers/openwebui_accounts_controller.dart'
    show waitingMessagesOf;
import 'package:riverpod/riverpod.dart';

/// What waits behind the answers of the windows' chats as their account is
/// left. It is stored beside the chats' drafts since it was queued, and is in
/// them again once its chat is closed, when they are read with the account.
final class WaitingMessages {
  WaitingMessages({
    required Iterable<ProviderContainer> Function() chats,
    required Future<void> Function() copied,
  }) : _chats = chats,
       _copied = copied;

  /// The chats that a change of account closes.
  final Iterable<ProviderContainer> Function() _chats;

  /// Done once the copies of queued files that are being made are.
  final Future<void> Function() _copied;

  /// By the chat whose queue was held for the account to be left: has it wait on
  /// as before.
  final _held = <(ProviderContainer, void Function())>[];
  int _changes = 0;

  /// Whether some are there again with the account, and whether some, in a
  /// temporary chat, are not.
  ({bool kept, bool lost}) get now {
    final chats = [for (final chat in _chats()) waitingMessagesOf(chat)];
    return (
      kept: chats.any((chat) => chat.kept),
      lost: chats.any((chat) => chat.lost),
    );
  }

  /// Runs [change], which can leave the account ([keep]). Once no such change
  /// is on its way, the queues of an account that stayed go on.
  Future<T> during<T>(Future<T> Function() change) async {
    _changes++;
    try {
      return await change();
    } finally {
      if (--_changes == 0) _over();
    }
  }

  /// Holds what waits, and makes sure that it is stored. Where it isn't, the
  /// account is not to be left, and what waits goes on waiting for its answer. So
  /// it does where the account stays for another reason, once that is known
  /// ([during]).
  Future<void> keep() async {
    final stay = <(ProviderContainer, void Function())>[];
    try {
      for (final chat in [..._chats()]) {
        if (!chat.read(chatDraftQueueProvider.exists)) continue;
        final queues = chat.read(chatDraftQueueProvider.notifier);
        stay.add((
          chat,
          await queues.keepAll((queue, _) async {
            // Its storage is closed already: nothing more can be done for it.
            if (!chat.read(queueIsKeptProvider)) return false;
            await _copied();
            if (await queues.allKept(queue.id)) return false;
            throw StateError('what waits is not stored');
          }),
        ));
      }
    } on Object {
      for (final (_, back) in stay) {
        back();
      }
      rethrow;
    }
    _held.addAll(stay);
  }

  void _over() {
    final held = [..._held];
    _held.clear();
    for (final (chat, stay) in held) {
      if (_chats().any((open) => identical(open, chat))) stay();
    }
  }
}
