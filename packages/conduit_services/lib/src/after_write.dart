import 'package:conduit_protocol/conduit_protocol.dart';

/// What [read] gives back after a write the server has taken. Where it can't be
/// read, the error says that the write went through (`written`): told as failed,
/// it would be made a second time.
Future<T> afterWrite<T>(Future<T> Function() read) async {
  try {
    return await read();
  } on RpcError catch (error) {
    // Of another account by now: nothing here is that one's.
    if (error.code == ConduitErrorCodes.sessionExpired) rethrow;
    throw RpcError(
      code: error.code,
      args: {...error.args, 'written': 'true'},
      debugMessage: error.debugMessage,
    );
  } on Object catch (error) {
    throw RpcError(
      code: ConduitErrorCodes.serverError,
      args: const {'written': 'true'},
      debugMessage: 'written, but not read back: ${error.runtimeType}',
    );
  }
}
