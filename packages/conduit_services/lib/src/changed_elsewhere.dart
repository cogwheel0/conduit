import 'package:conduit_protocol/conduit_protocol.dart';

/// Refuses an edit whose form was filled with what is no longer saved. A form
/// is for the connection as it was: nothing of the two is merged.
const RpcError connectionChangedElsewhere = RpcError(
  code: ConduitErrorCodes.conflict,
  args: <String, String>{'reason': 'changedElsewhere'},
  debugMessage: 'the connection changed elsewhere; reopen it',
);

/// Refuses a new connection because the ones it joins changed meanwhile. It
/// has nothing to reopen: saved again, it joins them as they are now.
const RpcError connectionsChangedElsewhere = RpcError(
  code: ConduitErrorCodes.conflict,
  args: <String, String>{'reason': 'othersChangedElsewhere'},
  debugMessage: 'the connections changed elsewhere; try again',
);
