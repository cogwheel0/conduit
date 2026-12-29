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

  /// When Stop first took Send's place for it, in any box.
  DateTime? _stopAt;

  void sent(ChatSendPlaceholderHandle message) {
    _message = message;
    _stopAt = null;
  }

  /// [message] was refused: Send is there for it again.
  void refused(ChatSendPlaceholderHandle message) {
    if (identical(message, _message)) _message = null;
  }

  /// A box shows Stop. Only the first since the message went out counts, not
  /// one that comes with a chat whose answer already runs.
  void stopCame() {
    if (_message != null) _stopAt ??= clock.now();
  }

  /// The Stop of a box went: the next one is another answer's.
  void stopWent() {
    if (_stopAt != null) _message = null;
  }

  /// Whether a press on Stop now comes right after Send was in its place, in
  /// the chat the message went to.
  bool pressMeantForSend(WidgetRef ref) {
    final (message, at) = (_message, _stopAt);
    return message != null &&
        at != null &&
        clock.now().difference(at) < kStopTakesSendsPlace &&
        message.ownsActiveChat(ref);
  }
}
