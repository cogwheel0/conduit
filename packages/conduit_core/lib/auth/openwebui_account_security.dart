import 'package:meta/meta.dart';

/// Whether Open WebUI lets this account make and use an API key: the server
/// has API keys on (`features.enable_api_keys`, on unless it says false),
/// and the account is an admin or holds the `features.api_keys` permission
/// (off unless granted).
///
/// The web's `canUseApiKeys` (`settings-access.ts`), and the server's own
/// check on `/api/v1/auths/api_key` (`_check_api_key_permission`). The one
/// rule for offering the key in Settings and for refusing its calls.
bool openWebUiApiKeysOffered({
  required bool? enableApiKeys,
  required String? role,
  required Map<String, dynamic>? permissions,
}) {
  if (enableApiKeys == false) return false;
  if (role == 'admin') return true;
  final features = permissions?['features'];
  return features is Map && features['api_keys'] == true;
}

/// The account's two-step verification, from `/api/v1/auths/mfa/status`.
@immutable
class OpenWebUiTwoStepStatus {
  const OpenWebUiTwoStepStatus({
    required this.enabled,
    required this.required,
    required this.recoveryCodesRemaining,
  });

  /// An authenticator is set up for the account.
  final bool enabled;

  /// The server requires two-step verification for this sign-in. Open
  /// WebUI's Settings shows two-step verification only then, and manages
  /// it only when [enabled] too.
  final bool required;

  final int recoveryCodesRemaining;

  factory OpenWebUiTwoStepStatus.fromJson(Map<String, dynamic> json) {
    final remaining = json['recovery_codes_remaining'];
    return OpenWebUiTwoStepStatus(
      enabled: json['enabled'] == true,
      required: json['required'] == true,
      recoveryCodesRemaining: remaining is num ? remaining.toInt() : 0,
    );
  }

  /// Whether Settings offers Replace Authenticator and Generate Recovery
  /// Codes (the web's `status.required && status.enabled`).
  bool get manageable => required && enabled;

  @override
  String toString() =>
      'OpenWebUiTwoStepStatus(enabled: $enabled, required: $required, '
      'recoveryCodesRemaining: $recoveryCodesRemaining)';
}

/// What came of a request that changes the account: an API key made or
/// deleted, new recovery codes, a new authenticator confirmed. The one rule
/// for every such call:
///
/// | The answer                                   | The outcome |
/// |----------------------------------------------|-------------|
/// | 2xx, with or without a body this app can use | [made]      |
/// | 4xx: the server said no                      | [refused]   |
/// | anything else after the request left: no     | [unknown]   |
/// | answer, or a 5xx (a proxy's 502, 503 or 504  |             |
/// | included)                                    |             |
///
/// [unknown] is told as such and settled by reading the state again; it is
/// never retried by itself, and never told as a failure.
enum OpenWebUiChangeOutcome { made, refused, unknown }

/// [OpenWebUiChangeOutcome] for a change answered with [statusCode] (null
/// when no answer came).
OpenWebUiChangeOutcome openWebUiChangeOutcome(int? statusCode) =>
    switch (statusCode) {
      final code? when code >= 200 && code < 300 => OpenWebUiChangeOutcome.made,
      final code? when code >= 400 && code < 500 =>
        OpenWebUiChangeOutcome.refused,
      _ => OpenWebUiChangeOutcome.unknown,
    };

/// Why an API-key call was not done.
enum OpenWebUiAccountSecurityFailure {
  /// The server refused it: API keys are off, or this account may not
  /// use them.
  refused,

  /// The session itself was refused (401): not a matter of permission.
  sessionExpired,

  /// A change whose outcome is not known ([OpenWebUiChangeOutcome.unknown]):
  /// read the state again; never retry by itself.
  outcomeUnknown,

  /// A read that failed for any other reason.
  failed,
}

class OpenWebUiAccountSecurityException implements Exception {
  const OpenWebUiAccountSecurityException(this.failure);

  final OpenWebUiAccountSecurityFailure failure;

  @override
  String toString() => 'OpenWebUiAccountSecurityException(${failure.name})';
}

/// Classifies a failed API-key request: a change by
/// [openWebUiChangeOutcome], a read by its status alone.
OpenWebUiAccountSecurityFailure classifyOpenWebUiAccountSecurityError(
  int? statusCode, {
  required bool changes,
}) {
  if (statusCode == 401) return OpenWebUiAccountSecurityFailure.sessionExpired;
  if (changes) {
    return switch (openWebUiChangeOutcome(statusCode)) {
      OpenWebUiChangeOutcome.refused => OpenWebUiAccountSecurityFailure.refused,
      _ => OpenWebUiAccountSecurityFailure.outcomeUnknown,
    };
  }
  return statusCode == 403
      ? OpenWebUiAccountSecurityFailure.refused
      : OpenWebUiAccountSecurityFailure.failed;
}
