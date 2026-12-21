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
/// Open WebUI's Settings shows it only while the server requires it.
class OpenWebUiTwoStepStatus {
  const OpenWebUiTwoStepStatus({
    required this.enabled,
    required this.required,
    required this.recoveryCodesRemaining,
  });

  /// An authenticator is set up.
  final bool enabled;

  /// The server requires two-step verification for this sign-in.
  final bool required;

  final int recoveryCodesRemaining;

  /// The status in [json], or null when it is not one: an answer this app
  /// cannot read is a failed read, never a status.
  static OpenWebUiTwoStepStatus? fromJson(Object? json) {
    if (json is! Map) return null;
    final enabled = json['enabled'];
    final required = json['required'];
    final remaining = json['recovery_codes_remaining'];
    if (enabled is! bool || required is! bool || remaining is! num) {
      return null;
    }
    return OpenWebUiTwoStepStatus(
      enabled: enabled,
      required: required,
      recoveryCodesRemaining: remaining.toInt(),
    );
  }
}

/// What came of a request that changes the account, such as an API key made
/// or deleted. The one rule for every such call:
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

  /// The server wants a sign-in from the last few minutes for this change
  /// (403 `reauthentication_required`, Open WebUI 0.14.2 and later).
  signInTooOld,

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
  Object? detail,
}) {
  if (statusCode == 401) return OpenWebUiAccountSecurityFailure.sessionExpired;
  if (statusCode == 403 && detail == 'reauthentication_required') {
    return OpenWebUiAccountSecurityFailure.signInTooOld;
  }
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

/// Why a two-step change asked from Settings (new recovery codes) was not
/// made, by core's one rule for changes ([openWebUiChangeOutcome]) and the
/// server's answers (`utils/mfa.py` `manage_mfa`).
enum OpenWebUiTwoStepChangeFailure {
  /// The code was wrong or already used (401 "Invalid or already used
  /// code.").
  invalidCode,

  /// Too many codes for now (429).
  tooManyAttempts,

  /// The sign-in is more than five minutes old: sign in again first (403
  /// `reauthentication_required`).
  signInFirst,

  /// Any other refusal, such as two-step verification turned off or the
  /// server busy (another 4xx).
  refused,

  /// The session itself was refused (any other 401).
  sessionExpired,

  /// The step a replacement began with expired or no longer applies (401
  /// "This authentication step expired. Please start again."): start again
  /// with a current code.
  expired,

  /// No answer, or a 5xx, after the request left: the change may have been
  /// made. Never retried by itself.
  outcomeUnknown,
}

class OpenWebUiTwoStepChangeException implements Exception {
  const OpenWebUiTwoStepChangeException(this.failure);

  final OpenWebUiTwoStepChangeFailure failure;

  @override
  String toString() => 'OpenWebUiTwoStepChangeException(${failure.name})';
}

/// Classifies a failed two-step change answered with [statusCode] (null
/// when no answer came) and the server's [detail]. A wrong code and an
/// ended session are both 401: the detail tells them apart.
OpenWebUiTwoStepChangeFailure classifyOpenWebUiTwoStepChangeError(
  int? statusCode,
  Object? detail,
) {
  if (openWebUiChangeOutcome(statusCode) == OpenWebUiChangeOutcome.unknown) {
    return OpenWebUiTwoStepChangeFailure.outcomeUnknown;
  }
  final text = detail is String ? detail.toLowerCase() : '';
  return switch (statusCode) {
    429 => OpenWebUiTwoStepChangeFailure.tooManyAttempts,
    401 when text.contains('step expired') =>
      OpenWebUiTwoStepChangeFailure.expired,
    401 when text.contains('code') => OpenWebUiTwoStepChangeFailure.invalidCode,
    401 => OpenWebUiTwoStepChangeFailure.sessionExpired,
    403 when text == 'reauthentication_required' =>
      OpenWebUiTwoStepChangeFailure.signInFirst,
    422 => OpenWebUiTwoStepChangeFailure.invalidCode,
    _ => OpenWebUiTwoStepChangeFailure.refused,
  };
}
