import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/workspace/models/workspace_prompt_command.dart';
import 'package:conduit_core/features/workspace/models/workspace_skill_content.dart';
import 'package:conduit_core/features/workspace/models/workspace_tool_content.dart';
import 'package:test/test.dart';

/// The Mac app runs the same cases.
void main() {
  final file = jsonDecode(
    File('test/fixtures/workspace_ids.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  for (final item in (file['cases'] as List).cast<Map<String, dynamic>>()) {
    test(item['name'], () {
      final typed = item['typed'] as String;
      check(WorkspacePromptCommand.slugify(typed)).equals(item['id'] as String);
      check(WorkspaceSkillContent.slugify(typed)).equals(item['id'] as String);
      check(WorkspaceToolContent.nameToId(typed))
          .equals(item['toolId'] as String);
    });
  }
}
