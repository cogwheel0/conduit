import 'package:conduit_core/features/chat/services/openwebui_session_request.dart'
    show OpenWebUiAccountChangedException, OpenWebUiNotConnectedException;
import 'package:conduit_core/network/unanswered.dart' show gotNoAnswer;
import 'package:conduit_protocol/conduit_protocol.dart';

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
