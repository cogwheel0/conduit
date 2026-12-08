/// Who may share things to a group (`data.config.share` on the server):
/// nobody, the group's own members, or anyone.
enum OpenWebUiGroupShare {
  noOne,
  members,
  anyone;

  /// The server's value for it.
  Object get wire => switch (this) {
    noOne => false,
    members => 'members',
    anyone => true,
  };

  /// The setting [value] names, or null for one this app does not know
  /// (left as the server has it).
  static OpenWebUiGroupShare? parse(Object? value) => switch (value) {
    false || 'false' => noOne,
    'members' => members,
    true || 'true' => anyone,
    _ => null,
  };
}

/// One group on an Open WebUI server, as the admin panel shows it, with its
/// stored permissions as read (keys this app doesn't know included), so a
/// save can write only what changed into them.
final class OpenWebUiAdminGroup {
  const OpenWebUiAdminGroup({
    required this.id,
    required this.name,
    required this.description,
    required this.parentGroupId,
    required this.share,
    required this.memberCount,
    required this.updatedAt,
    required this.customPermissions,
    this.data = const <String, Object?>{},
    this.permissions = const <String, Object?>{},
  });

  final String id;
  final String name;
  final String description;
  final String? parentGroupId;

  /// Null for a value this app does not know.
  final OpenWebUiGroupShare? share;

  /// Direct members only, as the server counts them.
  final int memberCount;

  /// Seconds since the epoch: moves on every update and membership change.
  final int updatedAt;

  /// The group turns at least one switch on (a stored `false` grants
  /// nothing: the server ORs the defaults and every group).
  final bool customPermissions;

  /// The group's `data` as read, sent back with only the sharing changed:
  /// Open WebUI 0.11 writes the column whole (0.12 on merge it).
  final Map<String, Object?> data;

  /// The group's own permissions as stored (sparse: only what it grants).
  final Map<String, Object?> permissions;

  static OpenWebUiAdminGroup? fromServer(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    final data = json['data'];
    final config = data is Map ? data['config'] : null;
    final permissions = json['permissions'];
    final parent = json['parent_group_id'];
    return OpenWebUiAdminGroup(
      id: id,
      name: _text(json['name']),
      description: _text(json['description']),
      parentGroupId: parent is String && parent.isNotEmpty ? parent : null,
      share: OpenWebUiGroupShare.parse(config is Map ? config['share'] : null),
      memberCount: _int(json['member_count']),
      updatedAt: _int(json['updated_at']),
      customPermissions:
          permissions is Map &&
          permissions.values.any((s) => s is Map && s.values.contains(true)),
      data: data is Map ? Map<String, Object?>.from(data) : const {},
      permissions: permissions is Map
          ? Map<String, Object?>.from(permissions)
          : const {},
    );
  }

  /// The models the group's members start new chats with, in order: the
  /// ids `data.config.default_models` holds, trimmed and each once in its
  /// first place, as the server reads them (empty: the server's own).
  List<String> get defaultModels => switch (data['config']) {
    {'default_models': final List<Object?> ids} => {
      for (final id in ids)
        if (id is String && id.trim().isNotEmpty) id.trim(),
    }.toList(),
    _ => const <String>[],
  };

  @override
  String toString() => 'OpenWebUiAdminGroup(<redacted>)';
}

/// How a person belongs to a group.
enum OpenWebUiGroupMembership {
  direct,
  inherited,
  effective;

  String get wire => name;
}

/// One member of a group, as its members list shows them.
final class OpenWebUiAdminGroupMember {
  const OpenWebUiAdminGroupMember({
    required this.id,
    required this.name,
    required this.email,
    required this.role,
    required this.direct,
    required this.viaGroupIds,
  });

  final String id;
  final String name;
  final String email;
  final String role;

  /// A direct member (else a member of a subgroup).
  final bool direct;

  /// The subgroups that make an inherited member one.
  final List<String> viaGroupIds;

  static OpenWebUiAdminGroupMember? fromServer(Object? json) {
    if (json is! Map) return null;
    final id = json['id'];
    if (id is! String || id.isEmpty) return null;
    final via = json['via_group_ids'];
    return OpenWebUiAdminGroupMember(
      id: id,
      name: _text(json['name']),
      email: _text(json['email']),
      role: _text(json['role']),
      direct: json['membership_type'] != 'inherited',
      viaGroupIds: via is List
          ? List<String>.unmodifiable(via.whereType<String>())
          : const <String>[],
    );
  }

  @override
  String toString() => 'OpenWebUiAdminGroupMember(<redacted>)';
}

/// The server's page size for a group's members.
const int openWebUiGroupMembersPageSize = 30;

/// One page of a group's members, with the group's counts.
final class OpenWebUiAdminGroupMembersPage {
  const OpenWebUiAdminGroupMembersPage({
    required this.members,
    required this.total,
    required this.page,
    required this.direct,
    required this.inherited,
  });

  final List<OpenWebUiAdminGroupMember> members;

  /// Matches across every page.
  final int total;
  final int page;

  /// The group's direct and inherited member counts.
  final int direct;
  final int inherited;

  @override
  String toString() =>
      'OpenWebUiAdminGroupMembersPage(page: $page, total: $total, <redacted>)';
}

String _text(Object? value) => value is String ? value : '';

int _int(Object? value) => switch (value) {
  final int v => v,
  final num v => v.toInt(),
  _ => 0,
};

/// One model, knowledge base or tool a group can reach.
final class OpenWebUiAccessItem {
  const OpenWebUiAccessItem({required this.id, required this.name});

  final String id;
  final String name;

  @override
  String toString() => 'OpenWebUiAccessItem(<redacted>)';
}

/// What a group can reach of one kind, and how many there are in all.
final class OpenWebUiAccessList {
  const OpenWebUiAccessList({this.items = const [], this.total = 0});

  final List<OpenWebUiAccessItem> items;
  final int total;

  /// A list as the preview answers it; nothing for one it leaves out. A
  /// total below what is listed is the listed count.
  static OpenWebUiAccessList fromServer(Object? json) {
    if (json is! Map) return const OpenWebUiAccessList();
    final raw = json['items'];
    final items = [
      if (raw is List)
        for (final i in raw)
          if (i is Map && i['id'] is String && (i['id'] as String).isNotEmpty)
            OpenWebUiAccessItem(id: i['id'] as String, name: _text(i['name'])),
    ];
    final total = _int(json['total']);
    return OpenWebUiAccessList(
      items: List.unmodifiable(items),
      total: total < items.length ? items.length : total,
    );
  }
}

/// What a group's members can reach, from its preview: the models,
/// knowledge bases and tools (Open WebUI's access grants, defaults and
/// ancestors included).
final class OpenWebUiAdminGroupAccess {
  const OpenWebUiAdminGroupAccess({
    required this.models,
    required this.knowledge,
    required this.tools,
  });

  final OpenWebUiAccessList models;
  final OpenWebUiAccessList knowledge;
  final OpenWebUiAccessList tools;

  static OpenWebUiAdminGroupAccess? fromServer(Object? json) {
    if (json is! Map) return null;
    return OpenWebUiAdminGroupAccess(
      models: OpenWebUiAccessList.fromServer(json['models']),
      knowledge: OpenWebUiAccessList.fromServer(json['knowledge']),
      tools: OpenWebUiAccessList.fromServer(json['tools']),
    );
  }

  @override
  String toString() => 'OpenWebUiAdminGroupAccess(<redacted>)';
}
