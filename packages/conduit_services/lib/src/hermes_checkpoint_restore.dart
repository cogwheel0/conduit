import 'package:conduit_core/features/hermes/services/hermes_desktop_api_service.dart'
    show HermesDesktopApiService, HermesDesktopSessionTools, hermesSentSecrets;
import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesDesktopRpcException;
import 'package:conduit_core/services/server_said.dart';
import 'package:conduit_protocol/conduit_protocol.dart';

import 'server_said_args.dart';

/// Puts the files of [sessionId] back to the checkpoint [hash], and says why
/// not in what Hermes said.
Future<HermesCheckpointRestored> restoreHermesFiles(
  HermesDesktopApiService gateway,
  String sessionId,
  String hash,
) async {
  ServerSaid? said(String? raw) =>
      serverSaidIn(raw, name: 'Hermes', secrets: hermesSentSecrets(gateway));
  try {
    final result = await gateway.restoreCheckpoint(sessionId, hash);
    return HermesCheckpointRestored(
      success: result.success,
      error: result.success ? null : said(result.error)?.words,
      restoredFiles: result.restoredFiles,
      skippedUserEdits: result.skippedUserEdits,
      historyRemoved: result.historyRemoved,
    );
  } on HermesDesktopRpcException catch (error) {
    // Unanswered, it may have been made: the caller tells that itself.
    if (error.deliveryAmbiguous) rethrow;
    // Without a code Hermes did not answer, and the message is Conduit's own.
    final answered = error.code != null;
    throw RpcError(
      code: answered
          ? ConduitErrorCodes.conflict
          : ConduitErrorCodes.connectionFailed,
      args: saidArgs(answered ? said(error.message) : null),
      debugMessage: 'the restore was refused: ${error.message}',
    );
  }
}
