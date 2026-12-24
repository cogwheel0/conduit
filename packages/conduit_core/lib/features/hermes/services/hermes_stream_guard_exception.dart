import 'package:conduit_core/models/answer_failure.dart';

/// A fixed, provider-independent stream failure that is safe to show in UI.
final class HermesStreamGuardException implements Exception {
  const HermesStreamGuardException(
    this.message, {
    this.allowsCheckpointRecovery = false,
    this.code = AnswerErrorCode.unreadable,
  });

  final String message;
  final AnswerErrorCode code;

  /// Whether a caller with a separately pollable run identifier may replace
  /// this failed SSE transport with a bounded checkpoint lookup.
  ///
  /// Resource, shape, and absolute-duration failures remain fail-closed. Only
  /// an otherwise well-formed stream that stopped producing typed progress is
  /// eligible, and the recovery request must enforce its own limits.
  final bool allowsCheckpointRecovery;

  @override
  String toString() => 'HermesStreamGuardException: $message';
}
