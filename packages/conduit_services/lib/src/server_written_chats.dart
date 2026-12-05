import 'package:conduit_core/providers/app_providers.dart'
    show isServerWrittenChat;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart';

/// Refuses a change to [chatId] when it is a chat Open WebUI keeps out of
/// its lists that this core opened (a sub-agent's): it opens read-only
/// ([isServerWrittenChat]), whatever a window asks, though the server
/// would take the write.
void refuseServerWrittenChat(ProviderContainer container, String chatId) {
  if (!isServerWrittenChat(container, chatId)) return;
  throw RpcError(
    code: ConduitErrorCodes.unsupported,
    args: <String, String>{'chatId': chatId},
    debugMessage: "a sub-agent's chat is read-only here",
  );
}
