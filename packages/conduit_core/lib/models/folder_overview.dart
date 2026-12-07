import 'package:meta/meta.dart';

import '../features/automations/models/automation.dart';

/// An automation filed under a folder, as Open WebUI's folder page lists it
/// (`GET /api/v1/folders/{id}/automations`): whoever made it, with that
/// person's name and whether this account may edit it.
@immutable
final class FolderAutomationEntry {
  const FolderAutomationEntry({
    required this.automation,
    required this.userName,
    required this.canEdit,
  });

  final Automation automation;
  final String userName;
  final bool canEdit;

  factory FolderAutomationEntry.fromJson(Map<String, dynamic> json) =>
      FolderAutomationEntry(
        automation: Automation.fromJson(json),
        userName: (json['user_name'] ?? '').toString(),
        canEdit: json['can_edit'] == true,
      );
}

/// Someone who owns or wrote in a folder's chats, and in how many
/// (`GET /api/v1/folders/{id}/users`).
typedef FolderParticipant = ({String id, String name, int count});

/// A tag on a folder's chats, and on how many
/// (`GET /api/v1/folders/{id}/tags`).
typedef FolderTagCount = ({String id, String name, int count});

FolderParticipant? folderParticipantFromJson(Object? json) {
  if (json is! Map) return null;
  final id = json['id']?.toString() ?? '';
  if (id.isEmpty) return null;
  return (
    id: id,
    name: json['name']?.toString() ?? '',
    count: _count(json['count']),
  );
}

FolderTagCount? folderTagCountFromJson(Object? json) {
  if (json is! Map) return null;
  final id = json['id']?.toString() ?? '';
  if (id.isEmpty) return null;
  final name = json['name']?.toString() ?? '';
  return (id: id, name: name.isEmpty ? id : name, count: _count(json['count']));
}

int _count(Object? value) => switch (value) {
  final num n => n.toInt(),
  final String s => int.tryParse(s) ?? 0,
  _ => 0,
};
