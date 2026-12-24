import 'package:conduit_protocol/conduit_protocol.dart';

/// Refuses an edit whose form was filled with what is no longer saved. A form
/// is for the connection as it was: nothing of the two is merged.
const RpcError connectionChangedElsewhere = RpcError(
  code: ConduitErrorCodes.conflict,
  args: <String, String>{'reason': 'changedElsewhere'},
  debugMessage: 'the connection changed elsewhere; reopen it',
);
