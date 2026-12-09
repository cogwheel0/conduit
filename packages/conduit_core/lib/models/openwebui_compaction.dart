import 'package:meta/meta.dart';

/// What Open WebUI's Compact came to (`POST /api/v1/chats/{id}/compact`).
@immutable
class OpenWebUiCompaction {
  const OpenWebUiCompaction({required this.compacted, this.reason});

  /// The server summarized the older messages and stored the summary.
  final bool compacted;

  /// Why nothing was compacted: `too_short`, `empty`, `disabled`, or a
  /// newer server's own reason.
  final String? reason;
}
