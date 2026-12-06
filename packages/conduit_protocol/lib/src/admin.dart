import 'package:freezed_annotation/freezed_annotation.dart';

import 'redacted.dart';

part 'admin.freezed.dart';
part 'admin.g.dart';

// The Admin Panel of an Open WebUI account (`admin.*`).
//
// Every call names the account it was asked for: the daemon refuses it
// (`auth.sessionExpired`), with nothing sent, unless that account is the one
// in use, and drops the answer if another one took over while it was out.
// The daemon keeps no copy of any list: each page is asked for and
// answered. These types hold other people's names and emails, so none of
// them prints its fields.

/// The column the user list is sorted by.
enum AdminUserSort { name, role, email, lastActive, created }

/// A role this app sends. A role the server stores but this app does not
/// know comes as written in [AdminUserRow.role] and is never sent back.
enum AdminRole { admin, user, pending }

/// Why a read answered nothing.
enum AdminReadFailure {
  /// The account is no longer an admin on its server.
  notAdmin,

  /// The person is not on the server (any more).
  notFound,

  /// The server could not be reached, or answered nothing usable.
  unreachable,
}

/// What came of a change: made (2xx), refused (4xx) or not known (no
/// answer, or a 5xx). Never retried by itself.
enum AdminChangeOutcome { made, refused, unknown }

/// Why the server refused a change, as far as its answer tells.
enum AdminRefusal {
  /// The server forbids it: the primary admin changed or deleted by another
  /// admin, the primary admin leaving the admin role, deleting yourself.
  prohibited,

  /// The person is not on the server (any more).
  notFound,

  /// Another account already has the email.
  emailTaken,

  /// The server does not read the email as an address.
  invalidEmail,

  /// The password breaks the server's rule.
  password,

  /// Any other refusal.
  other,
}

/// Params for `admin.users.list`.
@freezed
@redactedOutsideDart
abstract class AdminUserQuery with _$AdminUserQuery {
  const AdminUserQuery._();

  const factory AdminUserQuery({
    required String accountId,
    @Default('') String query,
    @Default(AdminUserSort.created) AdminUserSort sort,
    @Default(false) bool descending,

    /// From 1. One past the last page answers the last page.
    @Default(1) int page,
  }) = _AdminUserQuery;

  factory AdminUserQuery.fromJson(Map<String, dynamic> json) =>
      _$AdminUserQueryFromJson(json);

  @override
  String toString() => 'AdminUserQuery(<redacted>)';
}

/// One person, as the user list and its detail show them.
@freezed
@redactedOutsideDart
abstract class AdminUserRow with _$AdminUserRow {
  const AdminUserRow._();

  const factory AdminUserRow({
    required String id,
    @Default('') String name,
    @Default('') String email,

    /// As the server stores it: `admin`, `user`, `pending`, or a role this
    /// app does not know, which is shown as written and offers no change.
    @Default('') String role,

    /// Milliseconds since the epoch.
    @Default(0) int lastActiveAt,
    @Default(0) int createdAt,
  }) = _AdminUserRow;

  factory AdminUserRow.fromJson(Map<String, dynamic> json) =>
      _$AdminUserRowFromJson(json);

  @override
  String toString() => 'AdminUserRow(<redacted>)';
}

/// Reply to `admin.users.list`: one page, with the total and the page the
/// server answered for (the last one when the one asked for is past the
/// end).
@freezed
@redactedOutsideDart
abstract class AdminUserPage with _$AdminUserPage {
  const AdminUserPage._();

  const factory AdminUserPage({
    required String accountId,
    @Default('') String query,
    @Default(AdminUserSort.created) AdminUserSort sort,
    @Default(false) bool descending,
    @Default(1) int page,
    @Default(30) int pageSize,
    @Default(0) int total,
    @Default(<AdminUserRow>[]) List<AdminUserRow> items,

    /// Set when nothing could be read; [items] is then empty.
    AdminReadFailure? failure,
  }) = _AdminUserPage;

  factory AdminUserPage.fromJson(Map<String, dynamic> json) =>
      _$AdminUserPageFromJson(json);

  @override
  String toString() => 'AdminUserPage(<redacted>)';
}

/// Params for `admin.users.get`.
@freezed
@redactedOutsideDart
abstract class AdminUserRef with _$AdminUserRef {
  const AdminUserRef._();

  const factory AdminUserRef({
    required String accountId,
    required String userId,
  }) = _AdminUserRef;

  factory AdminUserRef.fromJson(Map<String, dynamic> json) =>
      _$AdminUserRefFromJson(json);

  @override
  String toString() => 'AdminUserRef(<redacted>)';
}

/// A group a person is in.
@freezed
@redactedOutsideDart
abstract class AdminGroupRef with _$AdminGroupRef {
  const AdminGroupRef._();

  const factory AdminGroupRef({required String id, @Default('') String name}) =
      _AdminGroupRef;

  factory AdminGroupRef.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupRefFromJson(json);

  @override
  String toString() => 'AdminGroupRef(<redacted>)';
}

/// Reply to `admin.users.get`: the person as the server has them now.
@freezed
@redactedOutsideDart
abstract class AdminUserDetail with _$AdminUserDetail {
  const AdminUserDetail._();

  const factory AdminUserDetail({
    required String accountId,
    required String userId,

    /// Null with a [failure].
    AdminUserRow? user,
    @Default(<AdminGroupRef>[]) List<AdminGroupRef> groups,

    /// Active within the last few minutes, as the server says.
    @Default(false) bool isActive,

    /// The person is the account asking: the web offers no change of your
    /// own role, and neither does the panel.
    @Default(false) bool isSelf,
    AdminReadFailure? failure,
  }) = _AdminUserDetail;

  factory AdminUserDetail.fromJson(Map<String, dynamic> json) =>
      _$AdminUserDetailFromJson(json);

  @override
  String toString() => 'AdminUserDetail(<redacted>)';
}

/// Params for `admin.users.setRole`.
@freezed
@redactedOutsideDart
abstract class AdminRoleChange with _$AdminRoleChange {
  const AdminRoleChange._();

  const factory AdminRoleChange({
    required String accountId,
    required String userId,
    required AdminRole role,
  }) = _AdminRoleChange;

  factory AdminRoleChange.fromJson(Map<String, dynamic> json) =>
      _$AdminRoleChangeFromJson(json);

  @override
  String toString() => 'AdminRoleChange(<redacted>)';
}

/// Params for `admin.users.update`: only the fields given are changed.
@freezed
@redactedOutsideDart
abstract class AdminUserEdit with _$AdminUserEdit {
  const AdminUserEdit._();

  const factory AdminUserEdit({
    required String accountId,
    required String userId,
    String? name,
    String? email,
  }) = _AdminUserEdit;

  factory AdminUserEdit.fromJson(Map<String, dynamic> json) =>
      _$AdminUserEditFromJson(json);

  @override
  String toString() => 'AdminUserEdit(<redacted>)';
}

/// Params for `admin.users.setPassword`. The password signs the person out
/// on every device once set.
@freezed
@redactedOutsideDart
abstract class AdminPasswordChange with _$AdminPasswordChange {
  const AdminPasswordChange._();

  const factory AdminPasswordChange({
    required String accountId,
    required String userId,
    required String password,
  }) = _AdminPasswordChange;

  factory AdminPasswordChange.fromJson(Map<String, dynamic> json) =>
      _$AdminPasswordChangeFromJson(json);

  @override
  String toString() => 'AdminPasswordChange(<redacted>)';
}

/// Params for `admin.users.add`.
@freezed
@redactedOutsideDart
abstract class AdminUserNew with _$AdminUserNew {
  const AdminUserNew._();

  const factory AdminUserNew({
    required String accountId,
    required String name,
    required String email,
    required String password,
    required AdminRole role,
  }) = _AdminUserNew;

  factory AdminUserNew.fromJson(Map<String, dynamic> json) =>
      _$AdminUserNewFromJson(json);

  @override
  String toString() => 'AdminUserNew(<redacted>)';
}

/// Reply to `admin.users.add`: the new person's id when made (and the
/// server named it). Nothing else of the server's answer comes through.
@freezed
@redactedOutsideDart
abstract class AdminAddResult with _$AdminAddResult {
  const AdminAddResult._();

  const factory AdminAddResult({
    required String accountId,
    required AdminChangeOutcome outcome,
    String? userId,
    AdminRefusal? refusal,

    /// Refused because the account is no longer an admin.
    @Default(false) bool notAdmin,
  }) = _AdminAddResult;

  factory AdminAddResult.fromJson(Map<String, dynamic> json) =>
      _$AdminAddResultFromJson(json);

  @override
  String toString() => 'AdminAddResult(<redacted>)';
}

/// Reply to `admin.users.setRole`, `update`, `setPassword`,
/// `revokeSessions` and `delete`. After [AdminChangeOutcome.made] or
/// [AdminChangeOutcome.unknown] the person is read again: [detail] is that
/// read (with its own failure when it got nothing). After a refusal too, so
/// a person deleted meanwhile shows as gone.
@freezed
@redactedOutsideDart
abstract class AdminChangeResult with _$AdminChangeResult {
  const AdminChangeResult._();

  const factory AdminChangeResult({
    required AdminChangeOutcome outcome,
    required AdminUserDetail detail,

    /// Why, after [AdminChangeOutcome.refused].
    AdminRefusal? refusal,

    /// Refused because the account is no longer an admin.
    @Default(false) bool notAdmin,
  }) = _AdminChangeResult;

  factory AdminChangeResult.fromJson(Map<String, dynamic> json) =>
      _$AdminChangeResultFromJson(json);

  @override
  String toString() => 'AdminChangeResult(<redacted>)';
}
