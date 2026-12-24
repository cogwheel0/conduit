import 'package:freezed_annotation/freezed_annotation.dart';

import '../utils/json_parsing.dart';

part 'tool.freezed.dart';

@freezed
sealed class Tool with _$Tool {
  const Tool._();

  const factory Tool({
    required String id,
    required String name,
    String? description,
    String? userId,
    String? content,
    @Default(<Map<String, dynamic>>[]) List<Map<String, dynamic>> specs,
    Map<String, dynamic>? meta,
    @Default(<Map<String, dynamic>>[]) List<Map<String, dynamic>> accessGrants,
    @Default(false) bool writeAccess,

    /// The server's authoritative `has_user_valves` projection. Null means the
    /// source (an older cache row or a server that omits it) never said, so a
    /// refresh may still answer it; it is not a denial.
    bool? hasUserValves,

    /// The tool is an MCP server the user signs in to themselves (OAuth 2.1),
    /// and the server holds no sign-in of theirs. It can't be used until then.
    @Default(false) bool needsSignIn,

    /// The user is signed in to it themselves, so they can sign out of it.
    @Default(false) bool signedIn,
    int? createdAt,
    int? updatedAt,
  }) = _Tool;

  factory Tool.fromJson(Map<String, dynamic> json) {
    final meta = json['meta'] is Map
        ? Map<String, dynamic>.from(json['meta'] as Map)
        : null;
    final rawSpecs = json['specs'] ?? json['spec'];
    final rawGrants = json['access_grants'];
    final id = json['id']?.toString();
    final name = json['name']?.toString();
    if (id == null || id.isEmpty) {
      throw const FormatException('Tool JSON missing required "id" field.');
    }
    if (name == null || name.isEmpty) {
      throw const FormatException('Tool JSON missing required "name" field.');
    }

    return Tool(
      id: id,
      name: name,
      description:
          json['description']?.toString() ?? meta?['description']?.toString(),
      userId: json['user_id']?.toString(),
      content: json['content']?.toString(),
      specs: switch (rawSpecs) {
        List() =>
          rawSpecs.whereType<Map>().map(Map<String, dynamic>.from).toList(),
        Map() => <Map<String, dynamic>>[Map<String, dynamic>.from(rawSpecs)],
        _ => const <Map<String, dynamic>>[],
      },
      meta: meta,
      accessGrants: rawGrants is List
          ? rawGrants.whereType<Map>().map(Map<String, dynamic>.from).toList()
          : const [],
      writeAccess: json['write_access'] == true,
      hasUserValves: json['has_user_valves'] is bool
          ? json['has_user_valves'] as bool
          : null,
      // `system_oauth` marks a tool that uses the server's own single
      // sign-on: there is no sign-in of its own to open.
      needsSignIn:
          json['authenticated'] == false &&
          json['auth_type'] != 'system_oauth' &&
          id.startsWith('server:mcp:'),
      signedIn: json['authenticated'] == true && id.startsWith('server:mcp:'),
      createdAt: parseInt(json['created_at']),
      updatedAt: parseInt(json['updated_at']),
    );
  }

  Map<String, dynamic> toJson() => <String, dynamic>{
    'id': id,
    'name': name,
    if (description != null) 'description': description,
    if (userId != null) 'user_id': userId,
    if (content != null) 'content': content,
    if (specs.isNotEmpty) 'specs': specs,
    if (meta != null) 'meta': meta,
    if (accessGrants.isNotEmpty) 'access_grants': accessGrants,
    'write_access': writeAccess,
    if (hasUserValves != null) 'has_user_valves': hasUserValves,
    if (needsSignIn || signedIn) 'authenticated': signedIn,
    if (createdAt != null) 'created_at': createdAt,
    if (updatedAt != null) 'updated_at': updatedAt,
  };
}
