import 'package:freezed_annotation/freezed_annotation.dart';

import 'redacted.dart';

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
    /// The account the edit was asked for: when given, refused
    /// (`auth.sessionExpired`), with nothing saved, unless it is the one in
    /// use.
    String? accountId,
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

/// Params for `profile.signOutAll`: signs out of every saved Open WebUI and
/// LibreChat account, each as Sign Out signs out of one: its chats and notes on
/// this computer go with it, also those its server never got
/// (`accounts.keptOnlyHere`). Chats with Direct connections, Apple's models and
/// Hermes stay, and so do the Direct and Hermes connections; Settings › Data ›
/// Clear Local Data removes what of those is on this computer.
@freezed
abstract class SignOutAll with _$SignOutAll {
  const factory SignOutAll({
    /// Stops an answer being written, which otherwise refuses the sign-out
    /// before any account is gone (`blockedByActiveReply`).
    @Default(false) bool force,
  }) = _SignOutAll;

  factory SignOutAll.fromJson(Map<String, dynamic> json) =>
      _$SignOutAllFromJson(json);
}

/// The Open WebUI account's API key and two-step verification status, as
/// Settings › Profile shows them. Reply to `profile.security`. Carries no
/// secret: the key's value comes only from `profile.apiKey.get`, when it is
/// shown or copied, and from `profile.apiKey.create`, when it is made.
@freezed
abstract class AccountSecurityDto with _$AccountSecurityDto {
  const factory AccountSecurityDto({
    /// The server lets this account make an API key: API keys are on, and
    /// the account is an admin or holds the API keys permission.
    @Default(false) bool apiKeyOffered,

    /// The account has an API key.
    @Default(false) bool hasApiKey,

    /// The server shows a key once, when it is made (Open WebUI from
    /// 0.14.0): `profile.apiKey.get` then answers a hint of the key, which
    /// is never offered to copy. For a server whose version could not be
    /// read, whether the key it holds reads as a hint.
    @Default(false) bool apiKeyShownOnce,

    /// Two-step verification, or null when there is none to show: the
    /// server could not say for this session (one signed in with an API
    /// key), or [twoStepUnread].
    TwoStepStatusDto? twoStep,

    /// The two-step status could not be read: shown as a failed read with
    /// Try Again, never as no two-step verification.
    @Default(false) bool twoStepUnread,
  }) = _AccountSecurityDto;

  factory AccountSecurityDto.fromJson(Map<String, dynamic> json) =>
      _$AccountSecurityDtoFromJson(json);
}

/// The account's two-step verification, read only. Open WebUI shows it in
/// Settings only while the server requires it.
@freezed
abstract class TwoStepStatusDto with _$TwoStepStatusDto {
  const factory TwoStepStatusDto({
    /// An authenticator is set up.
    @Default(false) bool enabled,

    /// The server requires two-step verification for this sign-in.
    @Default(false) bool required,
    @Default(0) int recoveryCodesRemaining,
  }) = _TwoStepStatusDto;

  factory TwoStepStatusDto.fromJson(Map<String, dynamic> json) =>
      _$TwoStepStatusDtoFromJson(json);
}

/// Params for a `profile.*` change made for one Open WebUI account
/// (`profile.apiKey.create`, `profile.apiKey.delete`): refused
/// (`auth.sessionExpired`), with nothing changed, unless that account is the
/// one in use.
@freezed
abstract class AccountChangeRef with _$AccountChangeRef {
  const factory AccountChangeRef({required String accountId}) =
      _AccountChangeRef;

  factory AccountChangeRef.fromJson(Map<String, dynamic> json) =>
      _$AccountChangeRefFromJson(json);
}

/// Params for `profile.twoStep.regenerate`: a current authenticator code,
/// or one of the account's recovery codes, for the account it was typed for
/// (refused, with nothing changed, unless that account is the one in use).
@freezed
@redactedOutsideDart
abstract class AccountTwoStepCode with _$AccountTwoStepCode {
  const AccountTwoStepCode._();

  const factory AccountTwoStepCode({
    required String accountId,
    required String code,

    /// [code] is one of the account's recovery codes.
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
@redactedOutsideDart
abstract class ApiKeyValue with _$ApiKeyValue {
  const ApiKeyValue._();

  const factory ApiKeyValue({
    required String key,

    /// [key] is only a hint of the key (`sk-…abcd`), from a server that
    /// shows a key once: shown as a hint and never copied. For a server
    /// whose version could not be read, the value's own shape says which it
    /// is. It is kept as secret as a key all the same.
    @Default(false) bool hint,
  }) = _ApiKeyValue;

  factory ApiKeyValue.fromJson(Map<String, dynamic> json) =>
      _$ApiKeyValueFromJson(json);

  @override
  String toString() => 'ApiKeyValue(<redacted>)';
}

/// Reply to `profile.apiKey.create`: the key was made.
@freezed
@redactedOutsideDart
abstract class ApiKeyCreated with _$ApiKeyCreated {
  const ApiKeyCreated._();

  const factory ApiKeyCreated({
    /// The new key, from the answer that made it, or null when that answer
    /// carried none that could be read: the window then reads the key back
    /// (`profile.apiKey.get`), as far as the server shows it.
    String? key,

    /// The server shows a key once, or may be such a server: [key] cannot
    /// be read again.
    @Default(false) bool shownOnce,
  }) = _ApiKeyCreated;

  factory ApiKeyCreated.fromJson(Map<String, dynamic> json) =>
      _$ApiKeyCreatedFromJson(json);

  @override
  String toString() => 'ApiKeyCreated(<redacted>)';
}

/// One of the Open WebUI account's user variables: a name, and the value
/// Open WebUI puts in a model's system prompt for
/// `{{user.variables.<name>}}`. A value can be private, so [toString] leaves
/// it out.
@freezed
abstract class UserVariableDto with _$UserVariableDto {
  const UserVariableDto._();

  const factory UserVariableDto({
    required String name,
    @Default('') String value,
  }) = _UserVariableDto;

  factory UserVariableDto.fromJson(Map<String, dynamic> json) =>
      _$UserVariableDtoFromJson(json);

  @override
  String toString() => 'UserVariableDto($name, <redacted>)';
}

/// Reply to `profile.variables`: the account's user variables, in the
/// server's order.
@freezed
abstract class UserVariablesDto with _$UserVariablesDto {
  const UserVariablesDto._();

  const factory UserVariablesDto({
    @Default(<UserVariableDto>[]) List<UserVariableDto> variables,
  }) = _UserVariablesDto;

  factory UserVariablesDto.fromJson(Map<String, dynamic> json) =>
      _$UserVariablesDtoFromJson(json);

  @override
  String toString() => 'UserVariablesDto(${variables.length} variables)';
}

/// Params for `profile.variables.update`: every row of the form, in order,
/// for the account [accountId] (refused, `auth.sessionExpired`, with
/// nothing sent, unless it is the one in use). Rows are checked as Open
/// WebUI's web app checks them before anything is sent: a row with neither
/// a name nor a value is left out; the first row at fault is refused with
/// `invalidParams` and `args` `row` (its index) and `reason` (`name`,
/// `duplicate` or `tooLong`), or `reason` `tooLarge` for the whole set.
@freezed
abstract class UserVariablesEdit with _$UserVariablesEdit {
  const UserVariablesEdit._();

  const factory UserVariablesEdit({
    required String accountId,
    @Default(<UserVariableDto>[]) List<UserVariableDto> variables,

    /// The variables as the window last read them. When the rows save the
    /// same set, nothing is sent: a save that changes nothing never puts
    /// back an older set over a newer one.
    List<UserVariableDto>? saved,
  }) = _UserVariablesEdit;

  factory UserVariablesEdit.fromJson(Map<String, dynamic> json) =>
      _$UserVariablesEditFromJson(json);

  @override
  String toString() =>
      'UserVariablesEdit($accountId, ${variables.length} variables, '
      '${saved?.length} saved)';
}
