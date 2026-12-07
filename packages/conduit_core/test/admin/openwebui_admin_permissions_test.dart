import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_permissions.dart';
import 'package:test/test.dart';

/// A group's permissions as the admin panel edits them, read from what a
/// 0.13.5 server answered (`test/fixtures/admin_groups/a1c2/`, invented
/// groups): "Lamp Room" under "Lighthouse Keepers", which grants
/// `workspace.tools`.
void main() {
  Map<String, Object?> fixture(String name) =>
      jsonDecode(
            File(
              'test/fixtures/admin_groups/a1c2/$name.json',
            ).readAsStringSync(),
          )
          as Map<String, Object?>;

  test('a group is drawn from what the server returns: its own switches, '
      'what the defaults and its parents grant, unknown keys under their '
      'section, sensitive keys marked', () {
    final own = fixture('group_sparse')['permissions']! as Map<String, Object?>;
    final inherited =
        fixture('preview_child')['inherited_permissions']!
            as Map<String, Object?>;
    final entries = openWebUiPermissionEntries(
      own: own,
      inherited: inherited,
      defaults: fixture('default_permissions'),
    );
    OpenWebUiPermissionEntry at(String path) =>
        entries.singleWhere((e) => e.path == path);
    // Sections in the web's order; within one, the server's order, then
    // keys only the group has.
    check(entries.map((e) => e.section).toSet().toList()).deepEquals([
      'workspace',
      'sharing',
      'access_grants',
      'chat',
      'features',
      'settings',
    ]);
    check(
      entries.where((e) => e.section == 'features').last.key,
    ).equals('some_future_switch');
    // (path) → own, granted by default, sensitive
    final rows = <(String, bool?, bool, bool)>[
      ('workspace.tools', null, true, true), // the parent grants it
      ('features.api_keys', true, false, true),
      ('features.notes', null, true, false), // a default
      ('chat.temporary_enforced', true, false, false),
      ('features.some_future_switch', true, false, false), // unknown, kept
      // Not in the defaults read on 0.13.5, but the server fills it in
      // what groups inherit, and a group can grant it.
      ('sharing.automations', null, false, false),
    ];
    for (final (path, mine, granted, sensitive) in rows) {
      check(because: path, at(path).own).equals(mine);
      check(because: path, at(path).granted).equals(granted);
      check(because: path, at(path).sensitive).equals(sensitive);
    }
    // 0.12 doesn't fill what groups inherit: the defaults read does.
    final unfilled = openWebUiPermissionEntries(
      own: own,
      inherited: {
        'workspace': {'tools': true},
      },
      defaults: fixture('default_permissions'),
    );
    check(
      unfilled.singleWhere((e) => e.path == 'features.notes').granted,
    ).isTrue();
    // A group's own switch stays drawn when what it inherits there is a
    // value this app doesn't know (not granted, for drawing); a section
    // whose name has a dot is its own section.
    final odd = openWebUiPermissionEntries(
      own: {
        'features': {'future': true},
        'custom.section': {'flag': true},
        'custom': {'section.flag': false},
      },
      inherited: {
        'features': {'future': 'beta'},
      },
      defaults: const {},
    );
    check(
      odd.map((e) => (e.section, e.key, e.own, e.granted)).toList(),
    ).deepEquals([
      ('features', 'future', true, false),
      ('custom.section', 'flag', true, false),
      ('custom', 'section.flag', false, false),
    ]);
  });

  test('a save writes only the switches changed into the group as read: a '
      'sparse group stays sparse and keys this app does not know are kept', () {
    final stored = <String, Object?>{
      'features': {'api_keys': true, 'some_future_switch': 'beta'},
      'chat': {'temporary_enforced': true},
    };
    final before = jsonEncode(stored);
    // (changes) → what is sent
    final rows = <(Map<(String, String), bool>, Map<String, Object?>)>[
      (
        {('workspace', 'tools'): true},
        {
          'features': {'api_keys': true, 'some_future_switch': 'beta'},
          'chat': {'temporary_enforced': true},
          'workspace': {'tools': true},
        },
      ),
      (
        // Off is written as off: the group no longer grants it.
        {('features', 'api_keys'): false},
        {
          'features': {'api_keys': false, 'some_future_switch': 'beta'},
          'chat': {'temporary_enforced': true},
        },
      ),
      (<(String, String), bool>{}, stored),
    ];
    for (final (changes, sent) in rows) {
      check(
        because: '$changes',
        mergeOpenWebUiPermissions(stored, changes),
      ).deepEquals(sent);
    }
    // A section whose name has a dot is written as that section.
    check(
      mergeOpenWebUiPermissions(
        {
          'custom.section': {'flag': true},
        },
        {('custom.section', 'flag'): false},
      ),
    ).deepEquals({
      'custom.section': {'flag': false},
    });
    check(
      because: 'the read is left as it was',
      jsonEncode(stored),
    ).equals(before);
  });

  test('a save asks first only for the sensitive switches it turns on', () {
    // (changes) → the sensitive ones turned on, in the editor's order
    final rows = <(Map<String, bool>, List<String>)>[
      ({'workspace.tools': true, 'chat.edit': true}, ['workspace.tools']),
      ({'workspace.tools': false}, []),
      ({'chat.edit': true}, []),
      (
        {'features.code_interpreter': true, 'sharing.public_models': true},
        ['sharing.public_models', 'features.code_interpreter'],
      ),
    ];
    for (final (changes, asked) in rows) {
      check(
        because: '$changes',
        openWebUiSensitiveTurnedOn(changes),
      ).deepEquals(asked);
    }
  });
}
