import 'dart:async';

import 'package:riverpod/riverpod.dart';

/// Chats removed here because they were deleted elsewhere (on their server,
/// by another device): a host lets go of what it held for each, such as the
/// files held on this computer for its next message.
final class ChatPurges {
  final StreamController<String> _purged = StreamController<String>.broadcast();

  /// Each chat purged, by its id, as it goes.
  Stream<String> get stream => _purged.stream;

  void report(String chatId) {
    if (!_purged.isClosed) _purged.add(chatId);
  }

  Future<void> close() => _purged.close();
}

final chatPurgesProvider = Provider<ChatPurges>((ref) {
  final purges = ChatPurges();
  ref.onDispose(purges.close);
  return purges;
});
