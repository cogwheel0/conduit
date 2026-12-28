import 'package:conduit_core/network/same_origin_redirect_interceptor.dart'
    show failedForHttps;
import 'package:conduit_protocol/conduit_protocol.dart'
    show ConduitErrorCodes, RpcError;

const String _httpsOnly = 'httpsOnly';

/// The argument that says why a file did not go to the account's Open WebUI
/// server, if [error] was for that: it takes files at its https address only.
Map<String, String> httpsOnlyArgs(Object error) => failedForHttps(error)
    ? const <String, String>{_httpsOnly: 'true'}
    : const <String, String>{};

/// [send], a file on its way to that server, with [httpsOnlyArgs].
Future<void> sendingFile(Future<void> Function() send) async {
  try {
    await send();
  } on Object catch (error) {
    final args = httpsOnlyArgs(error);
    if (args.isEmpty) rethrow;
    throw RpcError(
      code: ConduitErrorCodes.serverError,
      args: args,
      debugMessage: 'the server takes files at its https address only',
    );
  }
}

/// Whether [error] is an answer with [httpsOnlyArgs].
bool saysHttpsOnly(Object error) =>
    error is RpcError && error.args[_httpsOnly] == 'true';
