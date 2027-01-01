import 'dart:math' show max;

import 'package:conduit_core/features/hermes/services/hermes_desktop_transport.dart'
    show HermesHeldEvents;

/// A turn waiting behind a Hermes chat's running turn, as a Desktop
/// Gateway's session authority lists it (`pending` in `session.resume` and
/// `session.info`). The queue is the gateway's: every client of the
/// session sees the same one, in the order it runs them.
final class HermesQueuedTurn {
  const HermesQueuedTurn({
    required this.id,
    required this.text,
    this.submissionId,
    this.editable = false,
  });

  /// The gateway's id for it (its admission id).
  final String id;
  final String text;

  /// The submission id it was queued under (`input_id`): an edit is
  /// recognised by it once its answer was lost.
  final String? submissionId;

  /// The gateway serves `replace` for it (`controls`): a text-only turn of
  /// a chat app's session.
  final bool editable;

  @override
  bool operator ==(Object other) =>
      other is HermesQueuedTurn &&
      other.id == id &&
      other.text == text &&
      other.submissionId == submissionId &&
      other.editable == editable;

  @override
  int get hashCode => Object.hash(id, text, submissionId, editable);

  @override
  String toString() => 'HermesQueuedTurn($id, editable: $editable)';
}

/// Where a turn that ended is stored in its session: the row of its question ([asked])
/// and the [last] one that was stored as it ended.
typedef HermesTurnRows = ({int asked, int last});

/// The rows that [receipt] names, a gateway's `persisted_turn`; null where it doesn't
/// list them.
HermesTurnRows? hermesTurnRows(Object? receipt) {
  if (receipt is! Map) return null;
  final (asked, listed) = (receipt['user_row_id'], receipt['row_ids']);
  if (asked is! int || asked <= 0 || listed is! List<Object?>) return null;
  final rows = listed.whereType<int>();
  if (rows.isEmpty) return null;
  return (asked: asked, last: rows.fold(asked, max));
}

/// A turn that the gateway began to run and no run of this client's follows: one
/// queued here, or another device's.
final class HermesStartedTurn {
  HermesStartedTurn({
    required this.storedId,
    required this.turn,
    required this.socket,
    required this.queuedHere,
    required this.events,
    this.before,
  });

  /// Where the turn before it is stored, if the gateway said so as that ended: what comes
  /// after is this one's.
  final HermesTurnRows? before;

  /// The session it runs in.
  final String storedId;

  /// As the gateway listed it while it waited.
  final HermesQueuedTurn turn;

  /// It was queued from here: another device's can have more than its words.
  final bool queuedHere;

  /// The socket that told of it.
  final int socket;

  /// What came of it since it began. Whoever follows it can come late, and after who
  /// follows the next one.
  final HermesHeldEvents events;
}

/// What became of an edit or a removal of a queued turn.
enum HermesQueueOutcome {
  /// Saved, or taken out of the queue.
  done,

  /// The turn had started before the gateway took the change: an edit was
  /// not used; a removal stopped it.
  started,

  /// The turn was no longer queued: removed or edited elsewhere.
  gone,

  /// The gateway takes no new words for this turn.
  unsupported,

  /// Hermes didn't answer and reading again did not settle it: the change
  /// may or may not have been made. The queue was read again.
  unknown,
}

/// The outcome of an edit, and the submission id it went under: an edit
/// whose outcome is [HermesQueueOutcome.unknown] is sent again under it,
/// and the gateway applies it once.
typedef HermesQueueEditResult = ({
  HermesQueueOutcome outcome,
  String submissionId,
});
