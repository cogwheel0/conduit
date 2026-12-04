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

/// Why an API-key call was not done.
enum OpenWebUiAccountSecurityFailure {
  /// The server refused it: API keys are off, or this account may not
  /// use them.
  refused,

  /// The request went out and no answer came back: the server may have
  /// acted (a key created or deleted). Read the state again; never retry
  /// by itself.
  outcomeUnknown,

  /// Any other failure the server answered with.
  failed,
}

class OpenWebUiAccountSecurityException implements Exception {
  const OpenWebUiAccountSecurityException(this.failure);

  final OpenWebUiAccountSecurityFailure failure;

  @override
  String toString() => 'OpenWebUiAccountSecurityException(${failure.name})';
}

/// Classifies a failed API-key request by its status: none means the
/// answer was lost after the request may have reached the server.
OpenWebUiAccountSecurityFailure classifyOpenWebUiAccountSecurityError(
  int? statusCode,
) => switch (statusCode) {
  null => OpenWebUiAccountSecurityFailure.outcomeUnknown,
  401 || 403 => OpenWebUiAccountSecurityFailure.refused,
  _ => OpenWebUiAccountSecurityFailure.failed,
};
