import 'package:conduit_core/features/chat/providers/chat_providers.dart'
    show chatMessageErrorFor;
import 'package:conduit_core/features/chat/services/answer_failure_rules.dart'
    show AnswerErrorCode, AnswerSource, withoutKeys;
import 'package:conduit_core/models/chat_message.dart'
    show AnswerFailure, ChatMessageError;
import 'package:conduit_core/features/chat/services/chat_backend_readiness.dart'
    show ChatBackendNotReady, ChatBackendNotReadyException;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatRefusalText;
import 'package:conduit_core/features/librechat/services/librechat_errors.dart'
    show LibreChatApiException;
import 'package:conduit_core/features/tailscale/services/tailscale_route_refused.dart';
import 'package:conduit_core/providers/app_providers.dart'
    show accountModelsUnread;
import 'package:conduit_core/services/chat_completion_transport.dart'
    show ChatCompletionHttpException, tailscaleAlwaysRefusalMessage;
import 'package:conduit_core/services/media_upload.dart'
    show kDirectChatOtherModelMessage;
import 'package:conduit_protocol/conduit_protocol.dart';
import 'package:riverpod/riverpod.dart' show ProviderContainer;

import 'message_blocks.dart' show shownFailureName;
import 'tailscale_refusal_error.dart';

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
    ChatBackendNotReady.tailscaleNotConnected => _outOfReach(
      TailscaleRefusalReason.off,
    ),
    ChatBackendNotReady.tailscaleNotInBuild => _outOfReach(
      TailscaleRefusalReason.notInBuild,
    ),
    ChatBackendNotReady.tailscaleNoRoute => _outOfReach(
      TailscaleRefusalReason.noRoute,
    ),
    ChatBackendNotReady.tailscaleNotAllowed => _outOfReach(
      TailscaleRefusalReason.notAllowed,
    ),
    ChatBackendNotReady.savedServersUnread => _outOfReach(
      TailscaleRefusalReason.savedServersUnread,
    ),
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

/// Refuses a turn there is no model for, while the account's server has not
/// said what it offers; [debugMessage] says it otherwise.
RpcError noModelRefusal(ProviderContainer container, String debugMessage) =>
    accountModelsUnread(container.read)
    ? backendRefusal(ChatBackendNotReady.modelsUnread, model: '')
    : RpcError(
        code: ConduitErrorCodes.unsupported,
        debugMessage: debugMessage,
      );

/// Why a request for an answer failed with [error], as its refusal's `args`:
/// `failure` is the core's `AnswerErrorCode`, `name` the connection it is about,
/// where it has one, and `words` what the server said, filtered. The window says
/// that code's sentence, as an answer's error block does. Empty where nothing is
/// known.
///
/// [source] is who the turn was asked of ([answerSourceOfTurn]): named, and what
/// was sent them taken out, as in the answer.
Map<String, String> answerFailureArgs(
  Object error, {
  required AnswerSource source,
}) => failureArgs(chatMessageErrorFor(error, source).failure);

/// [answerFailureArgs] of what is known already.
Map<String, String> failureArgs(AnswerFailure? failure) {
  final code = failure?.known;
  return code == null || code == AnswerErrorCode.unknown
      ? const {}
      : {
          'reason': 'answerFailure',
          'failure': code.name,
          'name': ?shownFailureName(failure!),
          'words': ?failure.words,
        };
}

/// The refusal of a new chat's first message whose answer ended with [error]
/// and no chat: whoever makes the chat (Hermes) never got it.
RpcError chatNotMade(ChatMessageError? error) {
  final args = failureArgs(error?.failure);
  final detail = error?.content ?? 'the message made no chat';
  return RpcError(
    code: switch (error?.failure?.known) {
      AnswerErrorCode.unreachable ||
      AnswerErrorCode.timedOut => ConduitErrorCodes.connectionFailed,
      _ => ConduitErrorCodes.serverError,
    },
    args: {'detail': detail, ...args},
    debugMessage: detail,
  );
}

/// [error], of a turn asked of [source], for the log, a Shortcut or a script:
/// its text, without what was sent them.
String failureDetail(Object error, {required AnswerSource source}) {
  final text = switch (error) {
    ChatCompletionHttpException() || ChatBackendNotReadyException() =>
      chatMessageErrorFor(error, source).content ?? '',
    _ when tailscaleAlwaysRefusalMessage(error) != null =>
      tailscaleAlwaysRefusalMessage(error)!,
    LibreChatApiException() => libreChatRefusalText(error),
    RpcError(:final debugMessage?) => debugMessage,
    StateError(:final message) => message,
    _ => '$error',
  };
  return withoutKeys(text, sensitiveValues: source.secrets) ?? '';
}

/// As a request to the connection would be refused. A device turns one away
/// however its server is routed, so that says nothing of it.
RpcError _outOfReach(TailscaleRefusalReason reason) => tailscaleRefusalRpcError(
  TailscaleRouteRefused(
    reason,
    always: reason != TailscaleRefusalReason.notAllowed,
  ),
)!;

/// The reason [backendRefusal] made [error] of, or null for any other error.
ChatBackendNotReady? backendRefusalReason(RpcError error) =>
    switch (error.args['reason']) {
      final reason?
          when error.code == ConduitErrorCodes.tailscaleNotConnected =>
        switch (TailscaleRefusalReason.values.asNameMap()[reason]) {
          TailscaleRefusalReason.notInBuild =>
            ChatBackendNotReady.tailscaleNotInBuild,
          TailscaleRefusalReason.noRoute =>
            ChatBackendNotReady.tailscaleNoRoute,
          TailscaleRefusalReason.notAllowed =>
            ChatBackendNotReady.tailscaleNotAllowed,
          TailscaleRefusalReason.savedServersUnread =>
            ChatBackendNotReady.savedServersUnread,
          _ => ChatBackendNotReady.tailscaleNotConnected,
        },
      final reason? => ChatBackendNotReady.values.asNameMap()[reason],
      null when error.args.containsKey('model') =>
        ChatBackendNotReady.modelUnavailable,
      null => null,
    };
