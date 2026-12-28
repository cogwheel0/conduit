import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// [said] in an `RpcError`'s arguments, for a line under the window's own
/// sentence.
Map<String, String> saidArgs(ServerSaid? said) => {
  if (said != null) ...{'name': said.name, 'detail': said.words},
};

ServerSaidDto? serverSaidDto(ServerSaid? said) =>
    said == null ? null : ServerSaidDto(name: said.name, words: said.words);
