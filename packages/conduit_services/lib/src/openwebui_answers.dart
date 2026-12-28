import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException, OpenWebUiNotConnectedException;
import 'package:conduit_core/features/librechat/services/librechat_answer_errors.dart'
    show libreChatNotReached;
import 'package:conduit_core/features/sharing/providers/resource_access_controller.dart'
    show ResourceAccessException, ResourceAccessFailure;
import 'package:conduit_core/models/chat_message.dart' show ChatMessage;
import 'package:conduit_core/network/unanswered.dart' show gotNoAnswer;
import 'package:conduit_protocol/conduit_protocol.dart';

/// The code of a request that failed with [error], to an account of either
/// server: whether that was reached.
String failedOrNotReachedCode(Object error) =>
    error is OpenWebUiNotConnectedException ||
        gotNoAnswer(error) ||
        unconfirmedAccess(error).isNotEmpty ||
        libreChatNotReached(error)
    ? ConduitErrorCodes.connectionFailed
    : ConduitErrorCodes.serverError;

/// The failures the answers of [messages] show.
Set<Object> answerFailures(List<ChatMessage> messages) =>
    Set.identity()..addAll([for (final message in messages) ?message.error]);

/// [error], marked `inAnswer` where an answer of [messages] shows a failure
/// it did not [before] the turn: a window needs no word of its own beside it.
RpcError toldInAnswer(
  RpcError error,
  Set<Object> before,
  List<ChatMessage>? messages,
) => messages == null || before.containsAll(answerFailures(messages))
    ? error
    : RpcError(
        code: error.code,
        args: {...error.args, 'inAnswer': 'true'},
        debugMessage: error.debugMessage,
      );

/// The reason a sharing sheet knows a save by that was not confirmed; none for
/// any other [error].
Map<String, String> unconfirmedAccess(Object error) => switch (error) {
  ResourceAccessException(
    failure: final failure && ResourceAccessFailure.notConfirmed,
  ) =>
    {'reason': failure.name},
  _ => const {},
};

/// Runs [change], which goes by the session that asked for it, and refuses
/// as the windows tell the two apart: another account is in charge, whose
/// it is not to hear of, or this one has no connection. [before] ends the
/// log line.
Future<T> asOpenWebUiSession<T>(
  String before,
  Future<T> Function() change,
) async {
  try {
    return await change();
  } on OpenWebUiAccountChangedException {
    throw RpcError(
      code: ConduitErrorCodes.sessionExpired,
      args: const <String, String>{'reason': 'account'},
      debugMessage: 'the account changed before $before',
    );
  } on OpenWebUiNotConnectedException {
    throw RpcError(
      code: ConduitErrorCodes.connectionFailed,
      debugMessage: 'the account had no connection before $before',
    );
  } on Object catch (error) {
    if (!gotNoAnswer(error)) rethrow;
    throw RpcError(
      code: ConduitErrorCodes.connectionFailed,
      debugMessage: 'the server gave no answer before $before',
    );
  }
}
