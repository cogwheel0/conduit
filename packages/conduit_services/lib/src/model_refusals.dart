import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady;
import 'package:conduit_protocol/conduit_protocol.dart';

/// Why a turn has no model to run with, or its backend cannot take it, as the
/// windows and pages are told. A `model` with no reason beside it says that
/// [model] is gone.
RpcError backendRefusal(ChatBackendNotReady reason, {required String model}) =>
    switch (reason) {
      ChatBackendNotReady.hermesNotConfigured ||
      ChatBackendNotReady.hermesTurnedOff => const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        args: <String, String>{'backend': 'hermes'},
        debugMessage: 'Hermes is not configured',
      ),
      ChatBackendNotReady.hermesAwaitsSignIn => const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        args: <String, String>{'backend': 'hermes'},
        debugMessage: 'sign in to Hermes first',
      ),
      ChatBackendNotReady.libreChatSignedOut => const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        args: <String, String>{'backend': 'libreChat'},
        debugMessage: 'sign in to LibreChat first',
      ),
      ChatBackendNotReady.openWebUiSignedOut => const RpcError(
        code: ConduitErrorCodes.unauthenticated,
        debugMessage: 'sign in before sending a turn',
      ),
      ChatBackendNotReady.modelUnavailable => RpcError(
        code: ConduitErrorCodes.notFound,
        args: <String, String>{'model': model},
        debugMessage: 'that model is not available',
      ),
      ChatBackendNotReady.modelsUnread => const RpcError(
        code: ConduitErrorCodes.serverError,
        retryable: true,
        args: <String, String>{'reason': 'modelsUnread'},
        debugMessage: 'the models of this chat could not be read',
      ),
    };
