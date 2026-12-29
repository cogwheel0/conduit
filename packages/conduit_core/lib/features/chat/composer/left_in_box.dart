import 'package:riverpod/riverpod.dart';

import '../../../models/chat_message.dart';
import '../../../providers/chat_picks_session.dart';
import '../providers/chat_providers.dart';
import '../views/transcript_rows.dart' show holdsAnswer;

/// What a message that failed left in its message box: the box and its files let go
/// of a message only once its turn runs, so one that never got that far is in its
/// chat, failed, and in the box too. Asked again from its chat (Retry, Sign In
/// Again) and answered, it is out of the box as well.
final leftInBoxProvider = Provider<LeftInBox>((ref) {
  final left = LeftInBox._(ref.container);
  ref.onDispose(left._close);
  return left;
});

typedef _Left = ({Object conversation, List<void Function()> takes});

final class LeftInBox {
  LeftInBox._(this._container);

  final ProviderContainer _container;
  final _left = <String, _Left>{};
  final _watches = <ProviderSubscription<Object?>>[];

  Object get _conversation =>
      _container.read(chatPicksSessionProvider.notifier).conversation;

  /// Message [id] of the chat on show failed, and is in its box still. [take] has
  /// it out of there, but for what was written since. It runs once, when the
  /// message is answered while its chat is on show.
  void left(String id, void Function() take) {
    (_left[id] ??= (conversation: _conversation, takes: [])).takes.add(take);
    if (_watches.isNotEmpty) return;
    _watches
      ..add(_container.listen(chatMessagesProvider, (_, _) => _look()))
      // The words of an answer are there before they are in its message.
      ..add(_container.listen(streamingContentProvider, (_, _) => _look()));
  }

  /// Message [from] is [to] from now on: asked again, or named by its server.
  void isNow(String from, String to) {
    if (_left.remove(from) case final left?) _left[to] = left;
  }

  void _look() {
    final messages = _container.read(chatMessagesProvider);
    final shown = _conversation;
    _left.removeWhere((_, left) => !identical(left.conversation, shown));
    for (final id in [..._left.keys]) {
      if (!_isAnswered(messages, id)) continue;
      for (final take in _left.remove(id)!.takes) {
        take();
      }
    }
    if (_left.isEmpty) _close();
  }

  bool _isAnswered(List<ChatMessage> messages, String id) {
    final at = messages.lastIndexWhere((message) => message.id == id);
    return at >= 0 &&
        messages
            .skip(at + 1)
            .takeWhile((message) => message.role != 'user')
            .any(
              (message) =>
                  message.error == null &&
                  message.metadata?['archivedVariant'] != true &&
                  (holdsAnswer(message) || _streams(message)),
            );
  }

  /// Whether words of [message] have come that are not in it yet.
  bool _streams(ChatMessage message) =>
      message.isStreaming &&
      (_container
              .read(chatMessagesProvider.notifier)
              .contentForStreamingMessage(message.id)
              ?.trim()
              .isNotEmpty ??
          false);

  void _close() {
    for (final watch in _watches) {
      watch.close();
    }
    _watches.clear();
  }
}
