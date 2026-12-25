import 'package:conduit_core/database/daos/outbox_dao.dart';

/// The next op of [outbox] was being sent when the app was killed, and the
/// app has started again.
Future<void> interruptNextSend(OutboxDao outbox) async {
  await outbox.claimNextRunnable(nowEpochSeconds: 1, busyChatIds: {});
  await outbox.resetInFlightToPending();
}
