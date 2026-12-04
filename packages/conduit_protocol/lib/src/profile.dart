import 'package:freezed_annotation/freezed_annotation.dart';

part 'profile.freezed.dart';
part 'profile.g.dart';

/// The signed-in Open WebUI account's profile, as Settings › Profile shows
/// it. Reply to `profile.get` and the `profile.*` edits.
@freezed
abstract class ProfileDto with _$ProfileDto {
  const factory ProfileDto({
    required String id,
    @Default('') String name,
    @Default('') String email,

    /// `admin`, `user` or `pending`, as the server says it.
    @Default('user') String role,
    String? username,

    /// The photo as a `data:` URL, or null when the account shows its
    /// initials (no photo, or the server's stock one).
    String? image,
    String? bio,

    /// `male`, `female`, or the user's own words; null when not said.
    String? gender,

    /// `yyyy-MM-dd`.
    String? dateOfBirth,

    /// The status's emoji, as the system draws it (Open WebUI saves a
    /// shortcode for it; one it does not know comes as saved).
    String? statusEmoji,
    String? statusMessage,

    /// The server lets accounts set a status (`profile.setStatus`): Open
    /// WebUI 0.13 with statuses turned on by its admin.
    @Default(false) bool statusEditable,
    @Default(true) bool isActive,

    /// The server lets accounts change their password here (Open WebUI's
    /// `enable_password_change_form`).
    @Default(true) bool passwordChangeAllowed,
  }) = _ProfileDto;

  factory ProfileDto.fromJson(Map<String, dynamic> json) =>
      _$ProfileDtoFromJson(json);
}

/// Params for `profile.update`: a null field is left alone, [clear] names
/// the ones to empty (`bio`, `gender`, `dateOfBirth`). The name may not be
/// empty.
@freezed
abstract class ProfileEdit with _$ProfileEdit {
  const factory ProfileEdit({
    String? name,
    String? bio,
    String? gender,
    String? dateOfBirth,
    @Default(<String>[]) List<String> clear,
  }) = _ProfileEdit;

  factory ProfileEdit.fromJson(Map<String, dynamic> json) =>
      _$ProfileEditFromJson(json);
}

/// Params for `profile.setStatus`: both empty clears the status. The emoji
/// is one emoji as typed or picked; it is saved as Open WebUI's shortcode
/// for it when it has one.
@freezed
abstract class ProfileStatusEdit with _$ProfileStatusEdit {
  const factory ProfileStatusEdit({
    @Default('') String emoji,
    @Default('') String message,
  }) = _ProfileStatusEdit;

  factory ProfileStatusEdit.fromJson(Map<String, dynamic> json) =>
      _$ProfileStatusEditFromJson(json);
}

/// Params for `profile.setImage`: an image file to use as the photo (scaled
/// to fit 250 pt, as the phone sends it), or, with [initials], a picture of
/// the name's initials.
@freezed
abstract class ProfileImageEdit with _$ProfileImageEdit {
  const factory ProfileImageEdit({
    String? path,
    @Default(false) bool initials,
  }) = _ProfileImageEdit;

  factory ProfileImageEdit.fromJson(Map<String, dynamic> json) =>
      _$ProfileImageEditFromJson(json);
}

/// Params for `profile.changePassword`.
@freezed
abstract class PasswordChange with _$PasswordChange {
  const factory PasswordChange({
    required String currentPassword,
    required String newPassword,
  }) = _PasswordChange;

  factory PasswordChange.fromJson(Map<String, dynamic> json) =>
      _$PasswordChangeFromJson(json);
}

/// Reply to `profile.changePassword`. [failure] is null when the password
/// changed (and, as on the phone, the account was signed out to sign in
/// again with it), else `wrongPassword` (the current one did not match),
/// `refused` (the server would not take the new one) or `failed`.
@freezed
abstract class PasswordChangeResult with _$PasswordChangeResult {
  const factory PasswordChangeResult({String? failure}) = _PasswordChangeResult;

  factory PasswordChangeResult.fromJson(Map<String, dynamic> json) =>
      _$PasswordChangeResultFromJson(json);
}

/// Params for `profile.signOutAll`: signs out of every saved Open WebUI
/// account (the phone's "Sign Out of All Accounts"), each as Sign Out signs
/// out of one: its chats on this computer go with it. Direct and Hermes
/// connections stay; Settings › Data › Clear Local Data removes those too.
@freezed
abstract class SignOutAll with _$SignOutAll {
  const factory SignOutAll({
    /// Stops an answer being written, which otherwise refuses the sign-out
    /// (`blockedByActiveReply`).
    @Default(false) bool force,
  }) = _SignOutAll;

  factory SignOutAll.fromJson(Map<String, dynamic> json) =>
      _$SignOutAllFromJson(json);
}

/// The Open WebUI account's API key and two-step verification, as Settings
/// › Profile shows them. Reply to `profile.security` and
/// `profile.apiKey.delete`. Carries no secret: the key's value comes only
/// from `profile.apiKey.get`, when it is shown or copied.
@freezed
abstract class AccountSecurityDto with _$AccountSecurityDto {
  const factory AccountSecurityDto({
    /// The server lets this account make an API key: API keys are on, and
    /// the account is an admin or holds the API keys permission.
    @Default(false) bool apiKeyOffered,

    /// The account has an API key.
    @Default(false) bool hasApiKey,

    /// Two-step verification, or null when the server could not say (as
    /// for a session signed in with an API key).
    TwoStepStatusDto? twoStep,
  }) = _AccountSecurityDto;

  factory AccountSecurityDto.fromJson(Map<String, dynamic> json) =>
      _$AccountSecurityDtoFromJson(json);
}

/// The account's two-step verification. Open WebUI shows it in Settings
/// only while the server requires it, and manages it there (a new
/// authenticator, new recovery codes) only once [enabled] too.
@freezed
abstract class TwoStepStatusDto with _$TwoStepStatusDto {
  const factory TwoStepStatusDto({
    /// An authenticator is set up.
    @Default(false) bool enabled,

    /// The server requires two-step verification for this account.
    @Default(false) bool required,
    @Default(0) int recoveryCodesRemaining,
  }) = _TwoStepStatusDto;

  factory TwoStepStatusDto.fromJson(Map<String, dynamic> json) =>
      _$TwoStepStatusDtoFromJson(json);
}

/// Params for a `profile.*` change made for one Open WebUI account
/// (`profile.apiKey.create`/`delete`, `profile.twoStep.cancel`,
/// `profile.signInAgain`): refused (`auth.sessionExpired`), with nothing
/// changed, unless that account is the one in use.
@freezed
abstract class AccountChangeRef with _$AccountChangeRef {
  const factory AccountChangeRef({required String accountId}) =
      _AccountChangeRef;

  factory AccountChangeRef.fromJson(Map<String, dynamic> json) =>
      _$AccountChangeRefFromJson(json);
}

/// Params for `profile.twoStep.replace`, `confirm` and `regenerate`: a
/// code, for the account it was typed for (refused, with nothing changed,
/// unless that account is the one in use).
@freezed
abstract class AccountTwoStepCode with _$AccountTwoStepCode {
  const AccountTwoStepCode._();

  const factory AccountTwoStepCode({
    required String accountId,
    required String code,

    /// [code] is one of the account's recovery codes (replace and
    /// regenerate only).
    @Default(false) bool recovery,
  }) = _AccountTwoStepCode;

  factory AccountTwoStepCode.fromJson(Map<String, dynamic> json) =>
      _$AccountTwoStepCodeFromJson(json);

  @override
  String toString() => 'AccountTwoStepCode(<redacted>)';
}

/// Reply to `profile.apiKey.get`: the key. The window keeps it only while
/// it shows or copies it.
@freezed
abstract class ApiKeyValue with _$ApiKeyValue {
  const ApiKeyValue._();

  const factory ApiKeyValue({required String key}) = _ApiKeyValue;

  factory ApiKeyValue.fromJson(Map<String, dynamic> json) =>
      _$ApiKeyValueFromJson(json);

  @override
  String toString() => 'ApiKeyValue(<redacted>)';
}
