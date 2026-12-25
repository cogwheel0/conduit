import 'dart:async';

import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show ChatSendPlaceholderHandle;

/// The turn of [send] as soon as that says it is stored, so its words can leave
/// the composer then: a send can last as long as its answer. Null when it ends
/// without that: the message was refused, or not written.
Future<ChatSendPlaceholderHandle?> onceStored(
  Future<void> Function(void Function(ChatSendPlaceholderHandle) onStored) send,
) {
  final stored = Completer<ChatSendPlaceholderHandle?>();
  void settle([ChatSendPlaceholderHandle? handle]) {
    if (!stored.isCompleted) stored.complete(handle);
  }

  unawaited(
    send(settle).then(
      (_) => settle(),
      onError: (Object error, StackTrace stack) {
        if (!stored.isCompleted) stored.completeError(error, stack);
      },
    ),
  );
  return stored.future;
}
