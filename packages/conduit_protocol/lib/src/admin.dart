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

  /// The parent picked for a group is not on the server (any more).
  parentNotFound,

  /// The parent picked for a group is the group or one of its subgroups.
  parentCycle,

  /// The group changed on the server since editing began: nothing was
  /// sent (the server keeps no version to merge against).
  changedElsewhere,

  /// Nothing was sent: the group couldn't be read before the change (an
  /// edit reads it first), or a password was held back from an address without
  /// https, so the server never saw it.
  notSent,

  /// The person is archived: Open WebUI (0.14.1 and later) adds no archived
  /// person to a group, so a members import can't add them.
  archived,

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

    /// The groups the person is directly in, as the server lists them.
    @Default(<String>[]) List<String> groupIds,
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

/// A model the Open WebUI server lists: its id and name.
@freezed
@redactedOutsideDart
abstract class AdminModelRef with _$AdminModelRef {
  const AdminModelRef._();

  const factory AdminModelRef({required String id, @Default('') String name}) =
      _AdminModelRef;

  factory AdminModelRef.fromJson(Map<String, dynamic> json) =>
      _$AdminModelRefFromJson(json);

  @override
  String toString() => 'AdminModelRef(<redacted>)';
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

/// Who may share things to a group.
enum AdminGroupShare { noOne, members, anyone }

/// How the members a group's list shows belong to it.
enum AdminGroupMembership { direct, inherited }

/// One group, as the panel shows it. Its permissions are not carried.
@freezed
@redactedOutsideDart
abstract class AdminGroup with _$AdminGroup {
  const AdminGroup._();

  const factory AdminGroup({
    required String id,
    @Default('') String name,
    @Default('') String groupDescription,
    String? parentGroupId,

    /// Null for a setting this app does not know.
    AdminGroupShare? share,

    /// Direct members only.
    @Default(0) int memberCount,

    /// Seconds since the epoch; moves on every update and membership change.
    @Default(0) int updatedAt,

    /// The group has permissions of its own (else it uses the defaults).
    @Default(false) bool customPermissions,

    /// The models its members start new chats with, in order; empty: the
    /// server's default models.
    @Default(<String>[]) List<String> defaultModels,
  }) = _AdminGroup;

  factory AdminGroup.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupFromJson(json);

  @override
  String toString() => 'AdminGroup(<redacted>)';
}

/// Params for `admin.groups.list`.
@freezed
@redactedOutsideDart
abstract class AdminGroupListQuery with _$AdminGroupListQuery {
  const AdminGroupListQuery._();

  const factory AdminGroupListQuery({required String accountId}) =
      _AdminGroupListQuery;

  factory AdminGroupListQuery.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupListQueryFromJson(json);

  @override
  String toString() => 'AdminGroupListQuery(<redacted>)';
}

/// Reply to `admin.groups.list`: every group on the server.
@freezed
@redactedOutsideDart
abstract class AdminGroupList with _$AdminGroupList {
  const AdminGroupList._();

  const factory AdminGroupList({
    required String accountId,
    @Default(<AdminGroup>[]) List<AdminGroup> groups,

    /// Whether this server (Open WebUI 0.14.0 and later, known) unassigns
    /// folder tasks when a group change takes edit access away: a parent
    /// move, a member's removal or a group's deletion. False when the
    /// version isn't known.
    @Default(false) bool unassignsTasks,
    AdminReadFailure? failure,
  }) = _AdminGroupList;

  factory AdminGroupList.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupListFromJson(json);

  @override
  String toString() => 'AdminGroupList(<redacted>)';
}

/// Params naming one group.
@freezed
@redactedOutsideDart
abstract class AdminGroupKey with _$AdminGroupKey {
  const AdminGroupKey._();

  const factory AdminGroupKey({
    required String accountId,
    required String groupId,
  }) = _AdminGroupKey;

  factory AdminGroupKey.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupKeyFromJson(json);

  @override
  String toString() => 'AdminGroupKey(<redacted>)';
}

/// One group read; null with a [failure].
@freezed
@redactedOutsideDart
abstract class AdminGroupDetail with _$AdminGroupDetail {
  const AdminGroupDetail._();

  const factory AdminGroupDetail({
    required String accountId,
    required String groupId,
    AdminGroup? group,
    AdminReadFailure? failure,
  }) = _AdminGroupDetail;

  factory AdminGroupDetail.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupDetailFromJson(json);

  @override
  String toString() => 'AdminGroupDetail(<redacted>)';
}

/// Params for `admin.groups.create`. No permissions: it uses the defaults.
@freezed
@redactedOutsideDart
abstract class AdminGroupNew with _$AdminGroupNew {
  const AdminGroupNew._();

  const factory AdminGroupNew({
    required String accountId,
    required String name,
    @Default('') String groupDescription,
    String? parentGroupId,
    @Default(AdminGroupShare.members) AdminGroupShare share,
  }) = _AdminGroupNew;

  factory AdminGroupNew.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupNewFromJson(json);

  @override
  String toString() => 'AdminGroupNew(<redacted>)';
}

/// Params for `admin.groups.update`: only what changed, with the `updatedAt` seen when editing began. Permissions are sent only when [permissionChanges] has some, and then the server replaces the group's whole permissions object.
@freezed
@redactedOutsideDart
abstract class AdminGroupEdit with _$AdminGroupEdit {
  const AdminGroupEdit._();

  const factory AdminGroupEdit({
    required String accountId,
    required String groupId,
    required int seenUpdatedAt,
    String? name,
    String? groupDescription,

    /// Move the group: to [parentGroupId], or to the top level when null.
    @Default(false) bool move,
    String? parentGroupId,
    AdminGroupShare? share,

    /// Switches changed in the group's permissions: written into the
    /// group's permissions as read just before the write, and the whole
    /// object sent (the server replaces it), so a change made elsewhere
    /// between that read and the write is put back.
    @Default(<AdminPermissionChange>[])
    List<AdminPermissionChange> permissionChanges,

    /// The group's default models, in order, when changed (`[]`: none, the
    /// server's own); null leaves them as stored.
    List<String>? defaultModels,
  }) = _AdminGroupEdit;

  factory AdminGroupEdit.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupEditFromJson(json);

  @override
  String toString() => 'AdminGroupEdit(<redacted>)';
}

/// One switch changed in a group's permissions.
@freezed
@redactedOutsideDart
abstract class AdminPermissionChange with _$AdminPermissionChange {
  const AdminPermissionChange._();

  const factory AdminPermissionChange({
    /// As the server names them (either may hold a dot).
    required String section,
    required String key,
    required bool value,
  }) = _AdminPermissionChange;

  factory AdminPermissionChange.fromJson(Map<String, dynamic> json) =>
      _$AdminPermissionChangeFromJson(json);

  @override
  String toString() => 'AdminPermissionChange(<redacted>)';
}

/// One switch of a group's permissions, as the server returns them.
@freezed
@redactedOutsideDart
abstract class AdminPermission with _$AdminPermission {
  const AdminPermission._();

  const factory AdminPermission({
    required String section,
    required String key,

    /// The group's own value; null when it doesn't set it (it grants
    /// nothing here).
    bool? own,

    /// Its members get it anyway, from the defaults or a parent group.
    @Default(false) bool granted,

    /// Turning it on asks first.
    @Default(false) bool sensitive,
  }) = _AdminPermission;

  factory AdminPermission.fromJson(Map<String, dynamic> json) =>
      _$AdminPermissionFromJson(json);

  @override
  String toString() => 'AdminPermission(<redacted>)';
}

/// Reply to `admin.groups.permissions`: a group's switches in the editor's
/// order, with the `updatedAt` they were read at; none with a [failure].
@freezed
@redactedOutsideDart
abstract class AdminGroupPermissions with _$AdminGroupPermissions {
  const AdminGroupPermissions._();

  const factory AdminGroupPermissions({
    required String accountId,
    required String groupId,
    @Default(0) int updatedAt,
    @Default(<AdminPermission>[]) List<AdminPermission> entries,
    AdminReadFailure? failure,
  }) = _AdminGroupPermissions;

  factory AdminGroupPermissions.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupPermissionsFromJson(json);

  @override
  String toString() => 'AdminGroupPermissions(<redacted>)';
}

/// One model, knowledge base or tool a group's members can reach.
@freezed
@redactedOutsideDart
abstract class AdminAccessItem with _$AdminAccessItem {
  const AdminAccessItem._();

  const factory AdminAccessItem({
    required String id,
    @Default('') String name,
  }) = _AdminAccessItem;

  factory AdminAccessItem.fromJson(Map<String, dynamic> json) =>
      _$AdminAccessItemFromJson(json);

  @override
  String toString() => 'AdminAccessItem(<redacted>)';
}

/// What a group reaches of one kind, with how many the server has.
@freezed
@redactedOutsideDart
abstract class AdminAccessList with _$AdminAccessList {
  const AdminAccessList._();

  const factory AdminAccessList({
    @Default(<AdminAccessItem>[]) List<AdminAccessItem> items,
    @Default(0) int total,
  }) = _AdminAccessList;

  factory AdminAccessList.fromJson(Map<String, dynamic> json) =>
      _$AdminAccessListFromJson(json);

  @override
  String toString() => 'AdminAccessList(<redacted>)';
}

/// Reply to `admin.groups.access`: the models, knowledge and tools a
/// group's members can reach; none with a [failure].
@freezed
@redactedOutsideDart
abstract class AdminGroupAccess with _$AdminGroupAccess {
  const AdminGroupAccess._();

  const factory AdminGroupAccess({
    required String accountId,
    required String groupId,
    @Default(AdminAccessList()) AdminAccessList models,
    @Default(AdminAccessList()) AdminAccessList knowledge,
    @Default(AdminAccessList()) AdminAccessList tools,
    AdminReadFailure? failure,
  }) = _AdminGroupAccess;

  factory AdminGroupAccess.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupAccessFromJson(json);

  @override
  String toString() => 'AdminGroupAccess(<redacted>)';
}

/// Params for `admin.permissions.defaults`.
@freezed
@redactedOutsideDart
abstract class AdminDefaultPermissionsQuery
    with _$AdminDefaultPermissionsQuery {
  const AdminDefaultPermissionsQuery._();

  const factory AdminDefaultPermissionsQuery({required String accountId}) =
      _AdminDefaultPermissionsQuery;

  factory AdminDefaultPermissionsQuery.fromJson(Map<String, dynamic> json) =>
      _$AdminDefaultPermissionsQueryFromJson(json);

  @override
  String toString() => 'AdminDefaultPermissionsQuery(<redacted>)';
}

/// Reply to `admin.permissions.defaults`: the switches every user starts from, in the editor's order (each `own` its stored value), at [version]; the server's stock values for Reset to Defaults in [stock]; none with a [failure].
@freezed
@redactedOutsideDart
abstract class AdminDefaultPermissions with _$AdminDefaultPermissions {
  const AdminDefaultPermissions._();

  const factory AdminDefaultPermissions({
    required String accountId,

    /// A digest of the defaults as read (the server keeps no version): a
    /// save is refused with nothing sent if they no longer read the same.
    @Default(0) int version,
    @Default(<AdminPermission>[]) List<AdminPermission> entries,
    @Default(<AdminPermissionChange>[]) List<AdminPermissionChange> stock,
    AdminReadFailure? failure,
  }) = _AdminDefaultPermissions;

  factory AdminDefaultPermissions.fromJson(Map<String, dynamic> json) =>
      _$AdminDefaultPermissionsFromJson(json);

  @override
  String toString() => 'AdminDefaultPermissions(<redacted>)';
}

/// Params for `admin.permissions.saveDefaults`: the switches changed, with the [seenVersion] editing began on. The server replaces the defaults whole, so the daemon writes these into the defaults as read just before the write and sends every section.
@freezed
@redactedOutsideDart
abstract class AdminDefaultPermissionsEdit with _$AdminDefaultPermissionsEdit {
  const AdminDefaultPermissionsEdit._();

  const factory AdminDefaultPermissionsEdit({
    required String accountId,
    required int seenVersion,
    @Default(<AdminPermissionChange>[])
    List<AdminPermissionChange> permissionChanges,
  }) = _AdminDefaultPermissionsEdit;

  factory AdminDefaultPermissionsEdit.fromJson(Map<String, dynamic> json) =>
      _$AdminDefaultPermissionsEditFromJson(json);

  @override
  String toString() => 'AdminDefaultPermissionsEdit(<redacted>)';
}

/// Reply to `admin.permissions.saveDefaults`: its outcome by the one rule, then the defaults read back (after a refusal too).
@freezed
@redactedOutsideDart
abstract class AdminDefaultPermissionsResult
    with _$AdminDefaultPermissionsResult {
  const AdminDefaultPermissionsResult._();

  const factory AdminDefaultPermissionsResult({
    required String accountId,
    required AdminChangeOutcome outcome,
    AdminRefusal? refusal,
    @Default(false) bool notAdmin,
    AdminDefaultPermissions? read,
  }) = _AdminDefaultPermissionsResult;

  factory AdminDefaultPermissionsResult.fromJson(Map<String, dynamic> json) =>
      _$AdminDefaultPermissionsResultFromJson(json);

  @override
  String toString() => 'AdminDefaultPermissionsResult(<redacted>)';
}

/// Reply to a group change: its outcome by the one rule, then the group read back (after a refusal too). [droppedUserIds] are people an add asked for whom the group still lacks after it.
@freezed
@redactedOutsideDart
abstract class AdminGroupChangeResult with _$AdminGroupChangeResult {
  const AdminGroupChangeResult._();

  const factory AdminGroupChangeResult({
    required String accountId,
    required AdminChangeOutcome outcome,

    /// The group changed; empty when an add's answer named none.
    @Default('') String groupId,
    AdminRefusal? refusal,
    @Default(false) bool notAdmin,
    AdminGroupDetail? detail,
    @Default(<String>[]) List<String> droppedUserIds,

    /// An add was made, but who is in the group couldn't be read after it:
    /// [droppedUserIds] is then empty and says nothing.
    @Default(false) bool membersUnchecked,
  }) = _AdminGroupChangeResult;

  factory AdminGroupChangeResult.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupChangeResultFromJson(json);

  @override
  String toString() => 'AdminGroupChangeResult(<redacted>)';
}

/// Params for `admin.groups.members`.
@freezed
@redactedOutsideDart
abstract class AdminGroupMembersQuery with _$AdminGroupMembersQuery {
  const AdminGroupMembersQuery._();

  const factory AdminGroupMembersQuery({
    required String accountId,
    required String groupId,
    @Default(AdminGroupMembership.direct) AdminGroupMembership membership,
    @Default('') String query,
    @Default(1) int page,
  }) = _AdminGroupMembersQuery;

  factory AdminGroupMembersQuery.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupMembersQueryFromJson(json);

  @override
  String toString() => 'AdminGroupMembersQuery(<redacted>)';
}

/// One member of a group.
@freezed
@redactedOutsideDart
abstract class AdminGroupMember with _$AdminGroupMember {
  const AdminGroupMember._();

  const factory AdminGroupMember({
    required String id,
    @Default('') String name,
    @Default('') String email,
    @Default('') String role,
    @Default(true) bool direct,

    /// The subgroups that make an inherited member one.
    @Default(<String>[]) List<String> viaGroupIds,
  }) = _AdminGroupMember;

  factory AdminGroupMember.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupMemberFromJson(json);

  @override
  String toString() => 'AdminGroupMember(<redacted>)';
}

/// Reply to `admin.groups.members`.
@freezed
@redactedOutsideDart
abstract class AdminGroupMembersPage with _$AdminGroupMembersPage {
  const AdminGroupMembersPage._();

  const factory AdminGroupMembersPage({
    required String accountId,
    required String groupId,
    @Default(AdminGroupMembership.direct) AdminGroupMembership membership,
    @Default('') String query,
    @Default(1) int page,
    @Default(30) int pageSize,
    @Default(0) int total,

    /// The group's direct and inherited member counts.
    @Default(0) int direct,
    @Default(0) int inherited,
    @Default(<AdminGroupMember>[]) List<AdminGroupMember> items,
    AdminReadFailure? failure,
  }) = _AdminGroupMembersPage;

  factory AdminGroupMembersPage.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupMembersPageFromJson(json);

  @override
  String toString() => 'AdminGroupMembersPage(<redacted>)';
}

/// Params for `admin.groups.addMembers` and `removeMembers`.
@freezed
@redactedOutsideDart
abstract class AdminGroupMemberChange with _$AdminGroupMemberChange {
  const AdminGroupMemberChange._();

  const factory AdminGroupMemberChange({
    required String accountId,
    required String groupId,
    @Default(<String>[]) List<String> userIds,
  }) = _AdminGroupMemberChange;

  factory AdminGroupMemberChange.fromJson(Map<String, dynamic> json) =>
      _$AdminGroupMemberChangeFromJson(json);

  @override
  String toString() => 'AdminGroupMemberChange(<redacted>)';
}

/// What an import file adds: people to the server (Name, Email, Password,
/// Role), or existing people to a group (Name, Email).
enum AdminImportKind { users, members }

/// What is wrong with one row of an import file; such a row is never sent.
enum AdminImportProblem {
  format,
  role,
  email,
  noPassword,
  noName,
  duplicateInFile,
}

/// Why a whole import file is refused, holding no row. [header]: its first
/// row doesn't name the kind's columns in order (Name, Email, Password,
/// Role; or Name, Email).
enum AdminImportFailure {
  unreadable,
  empty,
  tooLarge,
  tooManyRows,
  notAdmin,
  header,
}

/// Params for `admin.import.preview`: the file the daemon reads, by its
/// path (its bytes, passwords included, never cross the protocol).
@freezed
@redactedOutsideDart
abstract class AdminImportFile with _$AdminImportFile {
  const AdminImportFile._();

  const factory AdminImportFile({
    required String accountId,
    required String path,
    @Default(AdminImportKind.users) AdminImportKind kind,

    /// The group a members file adds to.
    String? groupId,
  }) = _AdminImportFile;

  factory AdminImportFile.fromJson(Map<String, dynamic> json) =>
      _$AdminImportFileFromJson(json);

  @override
  String toString() => 'AdminImportFile(<redacted>)';
}

/// One row of an import file as the preview shows it: whether it has a
/// password, never the password.
@freezed
@redactedOutsideDart
abstract class AdminImportRow with _$AdminImportRow {
  const AdminImportRow._();

  const factory AdminImportRow({
    /// Its line in the file, from 1 (the header).
    required int line,
    @Default('') String name,
    @Default('') String email,
    AdminRole? role,
    @Default(false) bool hasPassword,
    AdminImportProblem? problem,
  }) = _AdminImportRow;

  factory AdminImportRow.fromJson(Map<String, dynamic> json) =>
      _$AdminImportRowFromJson(json);

  @override
  String toString() => 'AdminImportRow(<redacted>)';
}

/// Reply to `admin.import.preview`: the file's rows under an [importId] the
/// daemon holds them by; none with a [failure].
@freezed
@redactedOutsideDart
abstract class AdminImportPreview with _$AdminImportPreview {
  const AdminImportPreview._();

  const factory AdminImportPreview({
    required String accountId,
    @Default('') String importId,
    @Default(AdminImportKind.users) AdminImportKind kind,
    String? groupId,
    @Default(<AdminImportRow>[]) List<AdminImportRow> rows,
    AdminImportFailure? failure,
  }) = _AdminImportPreview;

  factory AdminImportPreview.fromJson(Map<String, dynamic> json) =>
      _$AdminImportPreviewFromJson(json);

  @override
  String toString() => 'AdminImportPreview(<redacted>)';
}

/// Params for `admin.import.row` and `admin.import.check`: a row, by its
/// line, of the import held as [importId].
@freezed
@redactedOutsideDart
abstract class AdminImportRowKey with _$AdminImportRowKey {
  const AdminImportRowKey._();

  const factory AdminImportRowKey({
    required String accountId,
    required String importId,
    required int line,
  }) = _AdminImportRowKey;

  factory AdminImportRowKey.fromJson(Map<String, dynamic> json) =>
      _$AdminImportRowKeyFromJson(json);

  @override
  String toString() => 'AdminImportRowKey(<redacted>)';
}

/// A row's outcome: made, refused with the reason the server gave, or not
/// known (its answer never came). [retry]: the row may be sent again. For
/// a members row, the email lookup may have failed before the add request
/// (with [refusal] `notSent`): nothing of it was sent. Check Again may also
/// have found no person with its email or, for members, the person not in
/// the group (with no [refusal]); an add request may already have been
/// sent for it then.
@freezed
@redactedOutsideDart
abstract class AdminImportRowResult with _$AdminImportRowResult {
  const AdminImportRowResult._();

  const factory AdminImportRowResult({
    required String accountId,
    required String importId,
    required int line,
    required AdminChangeOutcome outcome,
    AdminRefusal? refusal,
    @Default(false) bool retry,

    /// Refused because the account is no longer an admin.
    @Default(false) bool notAdmin,

    /// The group of a members import is no longer on the server: nothing
    /// of the row was stored, and nothing more of the import can be sent.
    @Default(false) bool groupGone,
  }) = _AdminImportRowResult;

  factory AdminImportRowResult.fromJson(Map<String, dynamic> json) =>
      _$AdminImportRowResultFromJson(json);

  @override
  String toString() => 'AdminImportRowResult(<redacted>)';
}

/// Params for `admin.import.cancel`. An empty [importId] ends whatever
/// the calling window holds or is still reading: a window whose preview
/// call gave up never learned the id.
@freezed
@redactedOutsideDart
abstract class AdminImportKey with _$AdminImportKey {
  const AdminImportKey._();

  const factory AdminImportKey({
    required String accountId,
    required String importId,
  }) = _AdminImportKey;

  factory AdminImportKey.fromJson(Map<String, dynamic> json) =>
      _$AdminImportKeyFromJson(json);

  @override
  String toString() => 'AdminImportKey(<redacted>)';
}

/// How a save of the admin settings ended (`admin.settings.save`), from
/// the server's answer and a read of the settings made after it.
enum AdminSettingsOutcome {
  /// The read after holds every change as sent.
  made,

  /// The server answered, but the read after doesn't hold the settings in
  /// [AdminSettingsResult.notStored] as sent (it skips a value it doesn't
  /// take); the other changes were made.
  notStored,

  /// It isn't known whether the settings in [AdminSettingsResult.notKnown]
  /// were saved: the answer never came (or was a 5xx) and the read after
  /// doesn't show them, or the read after failed.
  unknown,

  /// Nothing was changed: [AdminSettingsResult.refusal] says why.
  refused,
}

/// Where admin settings come from: the admin config, or the models config
/// (default and pinned models). A read, a save or a check is about one.
enum AdminSettingsObject { config, models }

/// An admin setting's value: a switch's [flag], [text] (`''` for none), or
/// model [ids] in order.
@freezed
@redactedOutsideDart
abstract class AdminSettingValue with _$AdminSettingValue {
  const AdminSettingValue._();

  const factory AdminSettingValue({
    bool? flag,
    String? text,
    List<String>? ids,
  }) = _AdminSettingValue;

  factory AdminSettingValue.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingValueFromJson(json);

  @override
  String toString() => 'AdminSettingValue(<redacted>)';
}

/// One admin setting Conduit edits, by the server's own field name (such
/// as `ENABLE_SIGNUP`), as stored.
@freezed
@redactedOutsideDart
abstract class AdminSetting with _$AdminSetting {
  const AdminSetting._();

  const factory AdminSetting({
    required String key,
    required AdminSettingValue value,

    /// The value that, when a save turns the setting to it, asks first;
    /// null when no value does.
    AdminSettingValue? asksWhen,
  }) = _AdminSetting;

  factory AdminSetting.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingFromJson(json);

  @override
  String toString() => 'AdminSetting(<redacted>)';
}

/// Params for `admin.settings.get`.
@freezed
@redactedOutsideDart
abstract class AdminSettingsQuery with _$AdminSettingsQuery {
  const AdminSettingsQuery._();

  const factory AdminSettingsQuery({
    required String accountId,
    @Default(AdminSettingsObject.config) AdminSettingsObject object,
  }) = _AdminSettingsQuery;

  factory AdminSettingsQuery.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingsQueryFromJson(json);

  @override
  String toString() => 'AdminSettingsQuery(<redacted>)';
}

/// Reply to `admin.settings.get`: the settings Conduit edits that the
/// server holds, in the order they are shown, and the groups a default
/// group can be picked from, by name.
@freezed
@redactedOutsideDart
abstract class AdminSettings with _$AdminSettings {
  const AdminSettings._();

  const factory AdminSettings({
    required String accountId,
    @Default(AdminSettingsObject.config) AdminSettingsObject object,
    @Default(<AdminSetting>[]) List<AdminSetting> settings,
    @Default(<AdminGroupRef>[]) List<AdminGroupRef> groups,

    /// The settings were read but the groups weren't: [groups] is empty and
    /// says nothing about which groups the server has.
    @Default(false) bool groupsUnread,

    /// With the models config: the models the Open WebUI server itself
    /// lists for this account (never the app's own: Direct connections,
    /// Hermes, coding agents, a device's), the ones a model list may hold.
    @Default(<AdminModelRef>[]) List<AdminModelRef> serverModels,

    /// The models config was read but the server's models weren't:
    /// [serverModels] is empty and says nothing about them.
    @Default(false) bool serverModelsUnread,
    AdminReadFailure? failure,
  }) = _AdminSettings;

  factory AdminSettings.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingsFromJson(json);

  @override
  String toString() => 'AdminSettings(<redacted>)';
}

/// A setting changed in a save: its [value], and the value [seen] when it
/// was changed. [seen] is checked against a read of the server made just
/// before the write: if that read holds another value, nothing is sent. The
/// server keeps no version, so a change made elsewhere between that read
/// and the write is overwritten, and reads back as made.
@freezed
@redactedOutsideDart
abstract class AdminSettingChange with _$AdminSettingChange {
  const AdminSettingChange._();

  const factory AdminSettingChange({
    required String key,
    required AdminSettingValue value,
    required AdminSettingValue seen,
  }) = _AdminSettingChange;

  factory AdminSettingChange.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingChangeFromJson(json);

  @override
  String toString() => 'AdminSettingChange(<redacted>)';
}

/// Params for `admin.settings.save`: only the settings changed.
@freezed
@redactedOutsideDart
abstract class AdminSettingsEdit with _$AdminSettingsEdit {
  const AdminSettingsEdit._();

  const factory AdminSettingsEdit({
    required String accountId,
    @Default(AdminSettingsObject.config) AdminSettingsObject object,
    @Default(<AdminSettingChange>[]) List<AdminSettingChange> changes,
  }) = _AdminSettingsEdit;

  factory AdminSettingsEdit.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingsEditFromJson(json);

  @override
  String toString() => 'AdminSettingsEdit(<redacted>)';
}

/// Reply to `admin.settings.save`.
@freezed
@redactedOutsideDart
abstract class AdminSettingsResult with _$AdminSettingsResult {
  const AdminSettingsResult._();

  const factory AdminSettingsResult({
    required String accountId,
    required AdminSettingsOutcome outcome,

    /// Why, for [AdminSettingsOutcome.refused].
    AdminRefusal? refusal,
    @Default(false) bool notAdmin,

    /// With [AdminRefusal.changedElsewhere]: the changed settings the
    /// server held another value for than the one seen.
    @Default(<String>[]) List<String> changedElsewhere,
    @Default(<String>[]) List<String> notStored,
    @Default(<String>[]) List<String> notKnown,

    /// The settings as read after the save, or, when it was refused as
    /// changed elsewhere, as read just before; null when not read.
    AdminSettings? read,
  }) = _AdminSettingsResult;

  factory AdminSettingsResult.fromJson(Map<String, dynamic> json) =>
      _$AdminSettingsResultFromJson(json);

  @override
  String toString() => 'AdminSettingsResult(<redacted>)';
}
