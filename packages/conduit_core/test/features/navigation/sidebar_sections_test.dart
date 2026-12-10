import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/navigation/models/sidebar_sections.dart';
import 'package:conduit_core/models/conversation.dart';
import 'package:conduit_core/models/folder.dart';
import 'package:test/test.dart';

/// Runs the shared cases in `test/fixtures/sidebar_sections.json`, which a
/// Swift list is held to as well.
void main() {
  final file = jsonDecode(
    File('test/fixtures/sidebar_sections.json').readAsStringSync(),
  ) as Map<String, dynamic>;

  for (final raw in file['cases'] as List<dynamic>) {
    final testCase = raw as Map<String, dynamic>;
    test(testCase['name'] as String, () {
      final sections = sidebarChatSections(
        chats: [
          for (final chat in testCase['chats'] as List<dynamic>)
            _chat(chat as Map<String, dynamic>),
        ],
        folders: [
          for (final folder in testCase['folders'] as List<dynamic>)
            _folder(folder as Map<String, dynamic>),
        ],
        foldersEnabled: testCase['foldersEnabled'] as bool,
      );

      check(_describe(sections))
          .deepEquals(testCase['expected'] as Map<String, dynamic>);
    });
  }

  // Not a case of the file: JSON cannot say "the same object twice".
  test('one folder object listed twice shows once', () {
    final folder = Folder(id: 'f1', name: 'Garden', isExpanded: false);
    final sections = sidebarChatSections(
      chats: const [],
      folders: [folder, folder],
      foldersEnabled: true,
    );

    check(sections.folders.map((node) => node.folder.id)).deepEquals(['f1']);
  });
}

Conversation _chat(Map<String, dynamic> json) {
  final updatedAt = DateTime.fromMillisecondsSinceEpoch(
    json['updatedAtMs'] as int? ?? 0,
  );
  return Conversation(
    id: json['id'] as String,
    title: json['title'] as String,
    createdAt: updatedAt,
    updatedAt: updatedAt,
    pinned: json['pinned'] as bool? ?? false,
    archived: json['archived'] as bool? ?? false,
    folderId: json['folderId'] as String?,
  );
}

Folder _folder(Map<String, dynamic> json) => Folder(
  id: json['id'] as String,
  name: json['name'] as String,
  parentId: json['parentId'] as String?,
  isExpanded: json['expanded'] as bool? ?? false,
);

Map<String, Object?> _describe(SidebarChatSections sections) => {
  'pinned': [for (final chat in sections.pinned) chat.id],
  'folders': [for (final node in sections.folders) _describeNode(node)],
  'recent': [for (final chat in sections.recent) chat.id],
  'archived': [for (final chat in sections.archived) chat.id],
};

Map<String, Object?> _describeNode(SidebarFolderNode node) => {
  'id': node.folder.id,
  'chats': [for (final chat in node.chats) chat.id],
  'children': [for (final child in node.children) _describeNode(child)],
};
