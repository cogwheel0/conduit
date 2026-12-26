/// Whether an Open WebUI account with [role] may use the admin panel: only
/// `admin`. A role the server stores but this app does not know (Open WebUI
/// accepts any string) is not one.
bool openWebUiAdminPanelOffered({required String? role}) => role == 'admin';

/// The roles this app ever sends. Open WebUI stores whatever string it is
/// given, so the client keeps to the three its own web app offers.
enum OpenWebUiUserRole {
  admin,
  user,
  pending;

  /// The role [value] names, or null for one this app does not know.
  static OpenWebUiUserRole? parse(String? value) {
    for (final role in values) {
      if (role.name == value) return role;
    }
    return null;
  }
}

/// A column the user list is sorted by, and the server's `order_by` for it.
enum OpenWebUiUserSort {
  name('name'),
  role('role'),
  email('email'),
  lastActive('last_active_at'),
  created('created_at');

  const OpenWebUiUserSort(this.orderBy);

  final String orderBy;
}

/// The query string of one page of `GET /api/v1/users/`.
///
/// The server orders nothing when a search comes without a column, so a
/// search without one is sorted by name: each page is then a stable slice.
/// Without a search, the web's first order (oldest first). [archived]
/// keeps only the archived (true) or the others (false, as the web's list
/// asks first); null asks for everyone. A server before 0.14.1, which
/// archives no one, ignores it.
Map<String, Object> openWebUiUserListQuery({
  required String query,
  required OpenWebUiUserSort? sort,
  required bool descending,
  required int page,
  bool? archived = false,
}) {
  final search = query.trim();
  final column =
      sort ??
      (search.isEmpty ? OpenWebUiUserSort.created : OpenWebUiUserSort.name);
  return <String, Object>{
    if (search.isNotEmpty) 'query': search,
    'order_by': column.orderBy,
    'direction': sort == null ? 'asc' : (descending ? 'desc' : 'asc'),
    'page': page < 1 ? 1 : page,
    'archived': ?archived,
  };
}

/// The server's page size for the user list.
const int openWebUiUserPageSize = 30;

/// One person on an Open WebUI server, as the admin panel shows them: only
/// these fields leave the client. The server's row also carries the
/// person's settings, OAuth and SCIM records, bio and birthday; they are
/// dropped here and never kept, logged or sent on.
final class OpenWebUiAdminUser {
  const OpenWebUiAdminUser({
    required this.id,
    required this.name,
    required this.email,
    required this.role,
    required this.lastActiveAt,
    required this.createdAt,
    this.groupIds = const <String>[],
    this.archived = false,
  });

  final String id;
  final String name;
  final String email;

  /// As the server stores it, which may be a role this app does not know.
  final String role;

  /// Seconds since the epoch.
  final int lastActiveAt;
  final int createdAt;
  final List<String> groupIds;

  /// Archived (`archived_at` set: Open WebUI 0.14.1 and later). A server
  /// before 0.14.1 archives no one and sends no such field: false.
  final bool archived;

  /// The row of [json], or null when it has no id.
  static OpenWebUiAdminUser? fromServer(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    final groups = json['group_ids'];
    return OpenWebUiAdminUser(
      id: id,
      name: _text(json['name']),
      email: _text(json['email']),
      role: _text(json['role']),
      lastActiveAt: _seconds(json['last_active_at']),
      createdAt: _seconds(json['created_at']),
      groupIds: groups is List
          ? List<String>.unmodifiable(groups.whereType<String>())
          : const <String>[],
      archived: json['archived_at'] != null,
    );
  }

  @override
  String toString() => 'OpenWebUiAdminUser(<redacted>)';
}

/// One page of the user list.
final class OpenWebUiAdminUserPage {
  const OpenWebUiAdminUserPage({
    required this.users,
    required this.total,
    required this.page,
  });

  final List<OpenWebUiAdminUser> users;

  /// Matches across every page, as the server counted them for this page.
  final int total;
  final int page;

  /// The last page there is for [total] (1 when there are none).
  int get lastPage => lastPageFor(total);

  static int lastPageFor(int total) => total <= 0
      ? 1
      : (total + openWebUiUserPageSize - 1) ~/ openWebUiUserPageSize;

  @override
  String toString() =>
      'OpenWebUiAdminUserPage(page: $page, total: $total, <redacted>)';
}

/// One person with the groups they are in, from `GET /api/v1/users/{id}`.
final class OpenWebUiAdminUserDetail {
  const OpenWebUiAdminUserDetail({
    required this.user,
    required this.groups,
    required this.isActive,
  });

  final OpenWebUiAdminUser user;

  /// `(id, name)` of each group the person is in.
  final List<(String, String)> groups;
  final bool isActive;

  static OpenWebUiAdminUserDetail? fromServer(Object? json) {
    final user = OpenWebUiAdminUser.fromServer(json);
    if (user == null || json is! Map) return null;
    final groups = json['groups'];
    return OpenWebUiAdminUserDetail(
      user: user,
      groups: [
        if (groups is List)
          for (final g in groups)
            if (g is Map && g['id'] is String)
              (g['id'] as String, _text(g['name'])),
      ],
      isActive: json['is_active'] == true,
    );
  }

  @override
  String toString() => 'OpenWebUiAdminUserDetail(<redacted>)';
}

/// Why an admin call was not done.
enum OpenWebUiAdminFailure {
  /// The account is no longer an admin: `/api/v1/auths/` says so after the
  /// server refused an admin call with 401.
  notAdmin,

  /// The session itself ended: `/api/v1/auths/` refused it too, and the
  /// app's ordinary sign-in path takes over.
  sessionExpired,

  /// The person is not on the server (any more).
  notFound,

  /// The server said no to a change ([OpenWebUiChangeOutcome.refused]).
  refused,

  /// A change whose answer never came, or a 5xx: it may have been made.
  outcomeUnknown,

  /// A change that never went out: its password was held back
  /// (`PasswordNotSent`). Nothing was changed.
  notSent,

  /// A read that got no usable answer.
  unreachable,
}

/// Whether Open WebUI reads [email] as an address: exactly the rule its Add
/// User applies to the lower-cased address (`utils/misc.py`
/// `validate_email_format` on 0.13.4 and 0.13.5: an address ending in
/// `@localhost`, or one that starts with `x@y.z`). Its update route applies
/// no rule, so a changed email is checked here before it is sent; never a
/// stricter rule than the server's own.
bool openWebUiEmailFormatValid(String email) {
  final lower = email.toLowerCase();
  if (lower.endsWith('@localhost')) return true;
  return _emailShape.matchAsPrefix(lower) != null;
}

final _emailShape = RegExp(r'[^@]+@[^@]+\.[^@]+');

/// Why the server refused a change, as far as its answer tells.
enum OpenWebUiAdminRefusal {
  /// 403: the primary admin changed by another admin, the primary admin
  /// leaving the admin role, deleting yourself.
  prohibited,

  /// The person is not on the server (any more).
  notFound,

  /// Another account already has the email.
  emailTaken,

  /// The server does not read the email as an address.
  invalidEmail,

  /// The password breaks the server's rule (too long, or the pattern an
  /// admin set).
  password,

  /// The parent picked for a group is not on the server (any more).
  parentNotFound,

  /// The parent picked for a group is the group or one of its subgroups.
  parentCycle,

  /// Any other refusal.
  other,
}

/// The refusal a change's 4xx answer names. Open WebUI answers in fixed
/// English (`open_webui/constants.py` `ERROR_MESSAGES`), so the reason is
/// read from those words; the words themselves are never shown or kept.
/// A 400 to a change that carried a password, with no other reason, is the
/// password's: the server's password message is an admin's own hint.
OpenWebUiAdminRefusal openWebUiAdminRefusal(
  int? status,
  Object? body, {
  required bool sentPassword,
}) {
  final detail = body is Map && body['detail'] is String
      ? (body['detail'] as String).toLowerCase()
      : '';
  if (status == 403) return OpenWebUiAdminRefusal.prohibited;
  if (detail.contains('parent group not found')) {
    return OpenWebUiAdminRefusal.parentNotFound;
  }
  if (detail.contains('descendant of itself')) {
    return OpenWebUiAdminRefusal.parentCycle;
  }
  if (status == 404 ||
      detail.contains('could not find') ||
      detail.contains('group not found')) {
    return OpenWebUiAdminRefusal.notFound;
  }
  if (detail.contains('email is already registered')) {
    return OpenWebUiAdminRefusal.emailTaken;
  }
  if (detail.contains('email format')) {
    return OpenWebUiAdminRefusal.invalidEmail;
  }
  if (status == 400 && sentPassword) return OpenWebUiAdminRefusal.password;
  return OpenWebUiAdminRefusal.other;
}

final class OpenWebUiAdminException implements Exception {
  const OpenWebUiAdminException(
    this.failure, {
    this.observedRole,
    this.refusal,
  });

  final OpenWebUiAdminFailure failure;

  /// Why, for [OpenWebUiAdminFailure.refused].
  final OpenWebUiAdminRefusal? refusal;

  /// The account's own role, when a 401 sent the call to `/api/v1/auths/`
  /// and it answered.
  final String? observedRole;

  @override
  String toString() => 'OpenWebUiAdminException(${failure.name})';
}

/// What `/api/v1/auths/` said after an admin call was refused with 401.
enum OpenWebUiAdminAuthority { stillAdmin, notAdmin, sessionEnded, noAnswer }

String _text(Object? value) => value is String ? value : '';

int _seconds(Object? value) => switch (value) {
  final int v => v,
  final num v => v.toInt(),
  _ => 0,
};
