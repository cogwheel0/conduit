import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_groups.dart';
import 'package:conduit_core/admin/openwebui_admin_permissions.dart';
import 'package:conduit_core/models/backend_config.dart';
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
  Map<String, Object?> a1c3(String name) =>
      jsonDecode(
            File(
              'test/fixtures/admin_groups/a1c3/$name.json',
            ).readAsStringSync(),
          )
          as Map<String, Object?>;

  test('the defaults are drawn from what the server returns, each switch '
      'its stored value, none granted elsewhere, and only what it returns: '
      'sharing.automations is not in its shape on 0.13.5', () {
    final entries = openWebUiDefaultPermissionEntries(
      fixture('default_permissions'),
    );
    final chatEdit = entries.singleWhere((e) => e.path == 'chat.edit');
    check((chatEdit.own, chatEdit.granted)).equals((true, false));
    check(entries.where((e) => e.granted)).isEmpty();
    check(entries.map((e) => e.path)).not(
      (it) => it.contains('sharing.automations'),
    );
    check(entries.where((e) => e.section == 'sharing').length).equals(16);
  });

  test('a defaults save writes only the switches changed into the defaults '
      'as just read, keeps every section, and is checked against a version '
      'that moves with any change to them', () {
    final read = fixture('default_permissions');
    final body = openWebUiDefaultPermissionsBody(read, {
      ('chat', 'edit'): false,
    });
    check(body.keys).deepEquals(openWebUiPermissionSections);
    check((body['chat']! as Map)['edit']).equals(false);
    final unchanged = Map<String, Object?>.from(read)
      ..['chat'] = {...(read['chat']! as Map), 'edit': false};
    check(body).deepEquals(unchanged);
    // A change to a key the read doesn't have (the server would drop it,
    // or it was hidden) is never added.
    final invented = openWebUiDefaultPermissionsBody(read, {
      ('sharing', 'automations'): true,
      ('custom', 'flag'): true,
    });
    check(invented).deepEquals(read);
    // A section the read somehow lacks is still sent, empty: the server
    // refuses a body without all six.
    final short = Map<String, Object?>.from(read)..remove('settings');
    check(
      openWebUiDefaultPermissionsBody(short, const {})['settings']! as Map,
    ).isEmpty();
    // The version: the same for the same defaults whatever their key
    // order, another for any change, and within what JSON carries exactly.
    final reordered = {
      for (final k in read.keys.toList().reversed) k: read[k],
    };
    final v = openWebUiPermissionsVersion(read);
    check(openWebUiPermissionsVersion(reordered)).equals(v);
    check(openWebUiPermissionsVersion(body)).not((it) => it.equals(v));
    check(v).isGreaterOrEqual(0);
    check(v).isLessOrEqual((1 << 53) - 1);
    // What the server saved and reads back is what was asked, less the
    // keys its model doesn't have.
    check(openWebUiPermissionsVersion(a1c3('default_permissions_saved')))
        .equals(
          openWebUiPermissionsVersion(a1c3('default_permissions_after_save')),
        );
  });

  test('a switch whose server feature is off is hidden, as the web hides '
      'it; one the server did not say about, or said about for another '
      'server, is shown', () {
    const off = BackendConfig(
      serverId: 'server-a',
      enableWebSearch: false,
      enableMessageRating: false,
      enableUserWebhooks: false,
      enableCodeInterpreter: false,
      enableAutomations: false,
      enableCalendar: false,
      enableArtifacts: false,
    );
    check(
      openWebUiPermissionsHidden(config: off, activeServerId: 'server-a'),
    ).deepEquals({
      ('features', 'web_search'),
      ('chat', 'rate_response'),
      ('features', 'webhooks'),
      ('features', 'code_interpreter'),
      ('features', 'automations'),
      ('sharing', 'automations'),
      ('features', 'calendar'),
      ('sharing', 'public_calendars'),
      ('features', 'artifacts'),
      ('sharing', 'artifacts'),
      ('sharing', 'public_artifacts'),
    });
    check(
      openWebUiPermissionsHidden(config: off, activeServerId: 'server-b'),
    ).isEmpty();
    check(
      openWebUiPermissionsHidden(
        config: const BackendConfig(serverId: 'server-a'),
        activeServerId: 'server-a',
      ),
    ).isEmpty();
    check(
      openWebUiPermissionsHidden(config: null, activeServerId: 'server-a'),
    ).isEmpty();
  });
  test('the server\'s features hide the switches the web hides while each is '
      'off, and only when it says off', () {
    // (flag) → the switches hidden while it is false
    final rows = <String, Set<(String, String)>>{
      'enable_web_search': {('features', 'web_search')},
      'enable_message_rating': {('chat', 'rate_response')},
      'enable_user_webhooks': {('features', 'webhooks')},
      'enable_code_interpreter': {('features', 'code_interpreter')},
      'enable_automations': {
        ('features', 'automations'),
        ('sharing', 'automations'),
      },
      'enable_calendar': {
        ('features', 'calendar'),
        ('sharing', 'public_calendars'),
      },
      'enable_artifacts': {
        ('features', 'artifacts'),
        ('sharing', 'artifacts'),
        ('sharing', 'public_artifacts'),
      },
      'enable_tools': {
        ('workspace', 'tools'),
        ('workspace', 'tools_import'),
        ('workspace', 'tools_export'),
      },
      'enable_notes': {
        ('features', 'notes'),
        ('sharing', 'notes'),
        ('sharing', 'public_notes'),
      },
      'enable_folders': {('features', 'folders'), ('sharing', 'folders')},
      'enable_api_keys': {('features', 'api_keys')},
      // Encrypted channels need channels too.
      'enable_channels': {
        ('features', 'channels'),
        ('features', 'encrypted_channels'),
      },
      'enable_encrypted_channels': {('features', 'encrypted_channels')},
      'enable_image_generation': {('features', 'image_generation')},
      'enable_video_generation': {('features', 'video_generation')},
      'enable_memories': {('features', 'memories')},
      'enable_subagents': {('features', 'subagents')},
    };
    for (final MapEntry(key: flag, value: hidden) in rows.entries) {
      check(
        because: flag,
        openWebUiPermissionsHiddenByFeatures({flag: false}),
      ).deepEquals(hidden);
      check(
        because: '$flag on',
        openWebUiPermissionsHiddenByFeatures({flag: true}),
      ).isEmpty();
    }
    // Not reported, or not true or false: shown.
    check(openWebUiPermissionsHiddenByFeatures(const {})).isEmpty();
    check(
      openWebUiPermissionsHiddenByFeatures({'enable_notes': 'no'}),
    ).isEmpty();
  });

  test('what a group can reach is read from its preview: each list\'s items '
      'and the total it is out of, nothing for a list the server leaves out', () {
    final access = OpenWebUiAdminGroupAccess.fromServer({
      'group': {'id': 'g-lamp', 'name': 'Lamp Room'},
      'models': {
        'items': [
          {'id': 'model-lark', 'name': 'Lark'},
          {'id': 'model-wren', 'name': 'Wren'},
        ],
        'total': 5,
      },
      'knowledge': {'items': <Object?>[], 'total': 2},
      'tools': {
        'items': [
          {'id': 'tool-tide', 'name': 'Tide Table'},
          {'name': 'no id'},
        ],
        'total': 1,
      },
    });
    check(access).isNotNull();
    check(
      access!.models.items.map((i) => (i.id, i.name)),
    ).deepEquals([('model-lark', 'Lark'), ('model-wren', 'Wren')]);
    check(access.models.total).equals(5);
    check(access.knowledge.items).isEmpty();
    check(access.knowledge.total).equals(2);
    check(access.tools.items.map((i) => i.id)).deepEquals(['tool-tide']);
    // A total below what is listed is the listed count.
    check(access.tools.total).equals(1);
    final bare = OpenWebUiAdminGroupAccess.fromServer({'group': {}});
    check(bare!.models.items).isEmpty();
    check(bare.models.total).equals(0);
    check(OpenWebUiAdminGroupAccess.fromServer('nope')).isNull();
  });
}
