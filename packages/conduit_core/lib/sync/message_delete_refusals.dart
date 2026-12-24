import 'dart:async';

import 'package:conduit_core/features/auth/providers/unified_auth_providers.dart';
import 'package:riverpod/riverpod.dart';

/// The deletes of messages the server refused after the device had made them.
final messageDeleteRefusalsProvider = Provider<MessageDeleteRefusals>((ref) {
  final refusals = MessageDeleteRefusals(
    () => ref.mounted ? ref.read(currentUserProvider2)?.id : null,
  );
  ref.onDispose(refusals._late.close);
  return refusals;
});

/// Whoever deletes messages waits a moment for the server's word ([during]) and
/// says itself that it refused. A refusal after that is told once, by [late].
final class MessageDeleteRefusals {
  MessageDeleteRefusals(this._accountId);

  final String? Function() _accountId;
  final _awaited = <int>{};
  final _late = StreamController<String>.broadcast();

  /// The chats whose messages are back after a refusal nobody waited for.
  Stream<String> get late => _late.stream;

  /// Whether the server refused outbox op [seq] while [wait] ran.
  Future<bool> during(int seq, Future<void> Function() wait) async {
    _awaited.add(seq);
    try {
      await wait();
      return !_awaited.contains(seq);
    } finally {
      _awaited.remove(seq);
    }
  }

  /// The server refused op [seq], a delete in chat [chatId]. [bringBack] gives
  /// it up, and says whether the messages are back. Not done, and false, unless
  /// the account in charge is [askedBy]: only its refusal counts.
  Future<bool> refused(
    int seq,
    String chatId, {
    required Object? askedBy,
    required Future<bool> Function() bringBack,
  }) async {
    bool asked() => askedBy != null && askedBy == _accountId();
    if (!asked()) return false;
    final awaited = _awaited.remove(seq);
    if (await bringBack() && !awaited && asked() && !_late.isClosed) {
      _late.add(chatId);
    }
    return true;
  }
}
