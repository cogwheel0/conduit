import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatNotReached, libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_protocol/conduit_protocol.dart';

/// A copy of a LibreChat chat that was not made, as the windows read it: the
/// server was not reached, or refused it.
RpcError libreChatCopyError(LibreChatApiException error) {
  final said = libreChatRefusalText(error);
  return RpcError(
    code: libreChatNotReached(error)
        ? ConduitErrorCodes.connectionFailed
        : ConduitErrorCodes.serverError,
    args: <String, String>{'detail': said},
    debugMessage: 'the chat could not be duplicated: $said',
  );
}
