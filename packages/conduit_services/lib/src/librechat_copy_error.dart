import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatNotReached, libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_protocol/conduit_protocol.dart';

import 'server_said_args.dart';

/// A copy of a LibreChat chat that was not made, as the windows read it: the
/// server was not reached, or refused it, with what it said.
RpcError libreChatCopyError(LibreChatApiException error) {
  return RpcError(
    code: libreChatNotReached(error)
        ? ConduitErrorCodes.connectionFailed
        : ConduitErrorCodes.serverError,
    args: refusalArgs(error),
    debugMessage: 'the chat could not be copied: ${libreChatRefusalText(error)}',
  );
}
