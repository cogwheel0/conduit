import 'dart:async';

import 'package:riverpod/riverpod.dart';

import '../../../models/channel_message.dart';
import '../../../providers/app_providers.dart';
import 'channel_changes.dart';
import 'channel_drafts.dart';
import 'channel_providers.dart';

/// The messages that are heard to be deleted, also those in no list here.
final channelDeletedMessagesProvider =
    NotifierProvider<ChannelDeletedMessages, Set<String>>(
      ChannelDeletedMessages.new,
    );

class ChannelDeletedMessages extends Notifier<Set<String>> {
  @override
  Set<String> build() {
    ref.watch(openWebUiAuthSessionEpochProvider);
    return const {};
  }

  void add(String messageId) => state = {...state, messageId};
}

/// Whether the message that the next one in a channel answers is gone: deleted here,
/// heard to be deleted, or no longer on the server as its channel was read again
/// without it. Where the server can't be asked it is taken to be there.
final channelAnswerGoneProvider = NotifierProvider.autoDispose
    .family<ChannelAnswerGone, bool, ({String channelId, String messageId})>(
      ChannelAnswerGone.new,
    );

class ChannelAnswerGone extends Notifier<bool> {
  ChannelAnswerGone(this.of);

  final ({String channelId, String messageId}) of;

  /// Whether it is there, while that is asked.
  Future<bool>? asked;
  bool _listed = false;
  bool _gone = false;

  @override
  bool build() {
    final (:channelId, :messageId) = of;
    final isDeleted =
        ref.watch(
          channelDeletedMessagesProvider.select((ids) => ids.contains(messageId)),
        ) ||
        ref.watch(
          channelChangesProvider.select(
            (changes) => changes[messageId]?.deleted ?? false,
          ),
        );
    ref.listen(channelMessagesProvider(channelId), (_, messages) {
      if (messages.value case final messages?) _read(messages);
      _say();
    });
    if (!isDeleted) {
      _read(ref.read(channelMessagesProvider(channelId)).value ?? const []);
    }
    _isDeleted = isDeleted;
    return isDeleted || _gone;
  }

  bool _isDeleted = false;

  void _say() => state = _isDeleted || _gone;

  void _read(List<ChannelMessage> messages) {
    final wasListed = _listed;
    _listed = messages.any((message) => message.id == of.messageId);
    if (_listed) {
      asked = null;
      _gone = false;
      return;
    }
    // Further up than what is read, or gone: asked once until it is listed again.
    if (_gone || _isDeleted || asked != null && !wasListed) return;
    final ask = asked = ref
        .read(channelDraftsProvider)
        .stillThere(
          of.channelId,
          ChannelMessage(id: of.messageId, channelId: of.channelId),
        )
        .then((message) => message != null);
    unawaited(
      ask.then((isThere) {
        if (isThere || !ref.mounted || !identical(asked, ask)) return;
        _gone = true;
        _say();
      }),
    );
  }
}
