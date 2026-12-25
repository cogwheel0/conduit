import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_core/services/media_upload.dart'
    show kDirectChatOtherModelMessage;
import 'package:conduit_protocol/conduit_protocol.dart';

/// Why a turn has no model to run with, or its backend cannot take it, as the
/// windows and pages are told: by [reason]'s name. A `model` with no reason
/// beside it says that [model] is gone.
RpcError backendRefusal(ChatBackendNotReady reason, {required String model}) {
  RpcError notReady(String backend) => RpcError(
    code: ConduitErrorCodes.unauthenticated,
    args: <String, String>{'backend': backend, 'reason': reason.name},
    debugMessage: 'the backend cannot take a turn: ${reason.name}',
  );
  return switch (reason) {
    ChatBackendNotReady.hermesNotConfigured ||
    ChatBackendNotReady.hermesTurnedOff ||
    ChatBackendNotReady.hermesAwaitsSignIn => notReady('hermes'),
    ChatBackendNotReady.libreChatSignedOut => notReady('libreChat'),
    ChatBackendNotReady.openWebUiSignedOut => notReady('openWebUi'),
    ChatBackendNotReady.modelUnavailable => RpcError(
      code: ConduitErrorCodes.notFound,
      args: <String, String>{'model': model},
      debugMessage: 'that model is not available',
    ),
    ChatBackendNotReady.directChatOtherModel => RpcError(
      code: ConduitErrorCodes.unsupported,
      args: <String, String>{'reason': reason.name},
      debugMessage: kDirectChatOtherModelMessage,
    ),
    ChatBackendNotReady.modelCannotAnswer => RpcError(
      code: ConduitErrorCodes.unsupported,
      args: <String, String>{'reason': reason.name},
      debugMessage: 'that model cannot answer in this chat',
    ),
    ChatBackendNotReady.modelsUnread => RpcError(
      code: ConduitErrorCodes.serverError,
      retryable: true,
      args: <String, String>{'reason': reason.name},
      debugMessage: 'the models of this chat could not be read',
    ),
  };
}

/// The reason [backendRefusal] made [error] of, or null for any other error.
ChatBackendNotReady? backendRefusalReason(RpcError error) =>
    switch (error.args['reason']) {
      final reason? => ChatBackendNotReady.values.asNameMap()[reason],
      null when error.args.containsKey('model') =>
        ChatBackendNotReady.modelUnavailable,
      null => null,
    };
