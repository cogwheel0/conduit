import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/sharing/models/resource_access.dart';
import 'package:conduit_core/features/workspace/models/workspace_capabilities.dart';
import 'package:conduit_core/features/workspace/models/workspace_common.dart';
import 'package:conduit_core/features/workspace/models/workspace_grant_editor.dart';
import 'package:conduit_core/features/workspace/models/workspace_grants.dart';
import 'package:conduit_core/navigation/routes.dart';
import 'package:test/test.dart';

List<WorkspaceAccessGrantInput> _grants(Object? rows) => [
  for (final row in (rows as List).cast<List>())
    WorkspaceAccessGrantInput(
      principalType: WorkspacePrincipalType.values.byName(row[0] as String),
      principalId: row[1] as String,
      permission: WorkspaceGrantPermission.values.byName(row[2] as String),
    ),
];

void main() {
  final data = jsonDecode(
    File('test/fixtures/workspace_grant_editor.json').readAsStringSync(),
  ) as Map<String, dynamic>;
  final caps = WorkspaceCapabilities.fromPermissions(
    workspaceJsonMap(data['permissions']),
  );
  for (final row in workspaceJsonList(data['rights'])) {
    final kind = row['kind'] as String;
    test('$kind grant controls', () {
      final resource = ResourceKind.values
          .where((k) => k.name == kind)
          .firstOrNull;
      final rules = resource == null
          ? WorkspaceGrantRules.workspace(
              caps,
              WorkspaceSection.values.byName(kind),
            )
          : WorkspaceGrantRules.resource(
              caps,
              ResourceAccessSnapshot(
                kind: resource,
                resourceId: 'r',
                rawGrants: const [],
                writeAccess: true,
              ),
            );
      check({
        'kind': kind,
        'users': rules.canAdd(WorkspacePrincipalType.user),
        'groups': rules.canAdd(WorkspacePrincipalType.group),
        'write': rules.write,
        'visibility': rules.visibility,
        'server': rules.canChooseServer,
        'link': rules.canChooseLink,
      }).deepEquals(row);
    });
  }
  final directory = [
    for (final row in (data['directory'] as List).cast<List>())
      WorkspacePrincipalPreview(
        type: WorkspacePrincipalType.values.byName(row[0] as String),
        id: row[1] as String,
        name: row[2] as String,
      ),
  ];
  test('remote user search and local group filtering', () {
    for (final row in workspaceJsonList(data['searches'])) {
      final results = workspacePickerResults(
        directory,
        groups: row['groups'] as bool,
        query: row['query'] as String,
      );
      check(results.map((p) => p.id).toList()).deepEquals(row['ids']);
    }
  });
  test(
    'selection across tabs excludes existing and unavailable principals',
    () {
      for (final row in workspaceJsonList(data['selections'])) {
        final selection = WorkspacePrincipalSelection();
        for (final i in (row['taps'] as List).cast<int>()) {
          selection.toggle(
            directory[i],
            users: row['users'] as bool,
            groups: row['groups'] as bool,
            existing: workspaceStringList(row['existing']).toSet(),
          );
        }
        check([
          for (final p in selection.values) workspacePrincipalKey(p.type, p.id),
        ]).deepEquals(row['keys']);
      }
    },
  );
  test('recheck permissions for each edit and again at submission', () {
    final editor = WorkspaceGrantEditor(_grants(data['initial']));
    for (final row in workspaceJsonList(data['edits'])) {
      final rules = WorkspaceGrantRules(
        section: row['share'] == false
            ? WorkspaceSectionCapabilities.none
            : WorkspaceSectionCapabilities.all,
        users: row['users'] != false,
        groups: row['groups'] != false,
        write: row['write'] != false,
        saving: row['saving'] == true,
        readOnly: row['readOnly'] == true,
      );
      final type = WorkspacePrincipalType.values.byName(row['type'] as String);
      final id = row['id'] as String;
      final action = row['action'] as String;
      final changed = action == 'add'
          ? editor.add(rules, type, id)
          : editor.change(
              rules,
              type,
              id,
              WorkspaceGrantAction.values.byName(action),
            );
      check(changed).equals(row['changed'] as bool);
      check(editor.canSubmit(rules)).equals(row['canSubmit'] != false);
    }
    check(editor.edited).isTrue();
    check([
      for (final g in editor.grants)
        [g.principalType.name, g.principalId, g.permission.name],
    ]).deepEquals(data['edited']);
  });
  test(
    'a recipient removed and added back without Can edit keeps its write',
    () {
      final held = _grants([
        ['user', 'keen', 'read'],
        ['user', 'keen', 'write'],
      ]);
      final editor = WorkspaceGrantEditor(held);
      final chat = WorkspaceGrantRules(
        section: WorkspaceSectionCapabilities.all,
        users: true,
        groups: true,
        write: false,
      );
      const user = WorkspacePrincipalType.user;
      check(editor.change(chat, user, 'keen', WorkspaceGrantAction.remove))
          .isTrue();
      check(editor.add(chat, user, 'keen')).isTrue();
      check(editor.add(chat, user, 'fresh')).isTrue();
      check(editor.canSubmit(chat)).isTrue();
      check(workspacePrincipalCanWrite(editor.grants, user, 'keen')).isTrue();
      check(workspacePrincipalCanWrite(editor.grants, user, 'fresh')).isFalse();
    },
  );
  test('adopt the retained permissions even after a partial save', () {
    final submitted = _grants(data['edited']);
    for (final row in workspaceJsonList(data['saves'])) {
      final editor = WorkspaceGrantEditor(submitted)
        ..adopt(_grants(row['kept']));
      check(editor.edited).isFalse();
      check(workspaceGrantsRetained(submitted, editor.grants))
          .equals(row['complete'] as bool);
      check([
        for (final p in workspaceDroppedPrincipals(submitted, editor.grants))
          workspacePrincipalKey(p.type, p.id),
      ]).deepEquals(row['dropped']);
    }
  });
  test('only an explicit audience choice participates in reconciliation', () {
    for (final row in workspaceJsonList(data['audiences'])) {
      final editor = WorkspaceGrantEditor(
        const [],
        audience: ResourceAudience.values.byName(row['initial'] as String),
      );
      final rules = WorkspaceGrantRules(
        section: WorkspaceSectionCapabilities.all,
        users: true,
        groups: true,
        open: row['open'] == true,
      );
      editor.choose(
        rules,
        WorkspaceGeneralAccess.values.byName(row['choice'] as String),
      );
      check(editor.pickedAudience?.name).equals(row['picked'] as String?);
      final kept = ResourceAudience.values.byName(row['kept'] as String);
      check(
        workspaceGrantsRetained(
          editor.grants,
          editor.grants,
          picked: editor.pickedAudience,
          audience: kept,
        ),
      ).equals(row['complete'] as bool);
      editor.adopt(editor.grants, audience: kept);
      check(editor.pickedAudience).isNull();
      check(editor.edited).isFalse();
    }
  });
}
