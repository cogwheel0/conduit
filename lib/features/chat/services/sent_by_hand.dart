import 'package:clock/clock.dart';
import 'package:conduit_core/features/chat/composer/composer_busy.dart'
    show kStopTakesSendsPlace;
import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendPlaceholderHandle;
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// The message that last went out from a message box, whichever page the box
/// is on: a send on a folder's page brings Stop on the chat's.
final sentByHandProvider = Provider<SentByHand>((_) => SentByHand());

final class SentByHand {
  ChatSendPlaceholderHandle? _message;

  /// The message box that shows Stop for it: the one it was written in, then
  /// that of the page it opened.
  Object? _box;
  bool _opensPage = false;

  /// When Stop took Send's place for it in [_box].
  DateTime? _stopAt;

  void sent(Object box, ChatSendPlaceholderHandle message) {
    _message = message;
    _box = box;
    _opensPage = false;
    _stopAt = null;
  }

  /// The user is taken to the chat's own page: the box there has the message
  /// from when it first shows Stop.
  void opensPage() => _opensPage = _message != null;

  /// [message] was refused: Send is there for it again.
  void refused(ChatSendPlaceholderHandle message) {
    if (identical(message, _message)) _message = null;
  }

  /// [box] shows Stop. Only the first since the message went out counts, not
  /// one that comes with a chat whose answer already runs.
  void stopCame(Object box) {
    if (_message == null) return;
    if (_opensPage && box != _box) {
      _box = box;
      _opensPage = false;
      _stopAt = null;
    }
    if (box == _box) _stopAt ??= clock.now();
  }

  /// The Stop of [box] went: the next one is another answer's.
  void stopWent(Object box) {
    if (box == _box && _stopAt != null) _message = null;
  }

  /// Whether a press on Stop in [box] now comes right after Send was in its
  /// place, in the chat the message went to.
  bool pressMeantForSend(Object box, WidgetRef ref) {
    final (message, at) = (_message, _stopAt);
    return message != null &&
        at != null &&
        box == _box &&
        clock.now().difference(at) < kStopTakesSendsPlace &&
        message.ownsActiveChat(ref);
  }
}
