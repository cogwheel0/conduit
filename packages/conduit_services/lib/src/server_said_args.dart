import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

/// [said] in an `RpcError`'s arguments, for a line under the window's own
/// sentence.
Map<String, String> saidArgs(ServerSaid? said) => {
  if (said != null) ...{'name': said.name, 'detail': said.words},
};

/// [saidArgs] of a refused LibreChat request, with why the app says it was
/// refused where it has a sentence for that ([refusalCode]).
Map<String, String> refusalArgs(Object error) => {
  ...saidArgs(serverSaid(error)),
  'failure': ?refusalCode(error)?.name,
};

ServerSaidDto? serverSaidDto(ServerSaid? said) =>
    said == null ? null : ServerSaidDto(name: said.name, words: said.words);
