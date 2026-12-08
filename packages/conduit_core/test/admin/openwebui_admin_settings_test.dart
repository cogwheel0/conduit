import 'package:checks/checks.dart';
import 'package:conduit_core/admin/openwebui_admin_settings.dart';
import 'package:test/test.dart';

/// The admin config as a 0.13.5 server answers `GET
/// /api/v1/auths/admin/config` (`routers/auths.py` `ADMIN_CONFIG_KEYS`),
/// with invented values.
Map<String, Object?> _config({
  bool signup = false,
  String role = 'pending',
  Object? email,
}) => {
  'ENABLE_MFA': true,
  'MFA_ALLOW_OAUTH_BYPASS': false,
  'MFA_ALLOW_TRUSTED_HEADER_BYPASS': false,
  'SHOW_ADMIN_DETAILS': true,
  'ADMIN_EMAIL': email,
  'WEBUI_URL': 'https://owui.example.test',
  'ENABLE_LOGIN_FORM': true,
  'ENABLE_SIGNUP': signup,
  'ENABLE_API_KEYS': false,
  'ENABLE_API_KEYS_ENDPOINT_RESTRICTIONS': false,
  'API_KEYS_ALLOWED_ENDPOINTS': '',
  'DEFAULT_USER_ROLE': role,
  'DEFAULT_GROUP_ID': '',
  'DEFAULT_INTERFACE_SETTINGS': {'theme': 'dark'},
  'I18N': {
    'fr-FR': {'New Chat': 'Nouvelle discussion'},
  },
  'JWT_EXPIRES_IN': '4w',
  'ENABLE_COMMUNITY_SHARING': true,
  'ENABLE_MESSAGE_RATING': true,
  'ENABLE_FOLDERS': true,
  'FOLDER_MAX_FILE_COUNT': '',
  'AUTOMATION_MAX_COUNT': '',
  'AUTOMATION_MIN_INTERVAL': '',
  'AUTOMATION_MAX_CONCURRENT': null,
  'ENABLE_AUTOMATIONS': true,
  'ENABLE_AUTOMATION_WEBHOOKS': true,
  'ENABLE_CHANNELS': true,
  'ENABLE_COMMENTS': false,
  'ENABLE_NOTIFICATIONS': true,
  'ENABLE_ENCRYPTED_CHANNELS': false,
  'ENABLE_APPS': false,
  'CHANNEL_MODEL_RESPONSE_MODE': 'thread',
  'ENABLE_CALENDAR': true,
  'ENABLE_MEMORIES': true,
  'ENABLE_MEMORY_SYSTEM_CONTEXT': true,
  'ENABLE_SKILL_LAZY_LOADING': false,
  'SKILL_CONTENT_MAX_CHARS': null,
  'SKILL_PREVIEW_MAX_CHARS': 2000,
  'VIEW_CHAT_MAX_CHARS': null,
  'TOOL_OUTPUT_MAX_CHARS': null,
  'ENABLE_NOTES': true,
  'ENABLE_USER_WEBHOOKS': false,
  'ENABLE_USER_STATUS': true,
  'PENDING_USER_OVERLAY_TITLE': null,
  'PENDING_USER_OVERLAY_CONTENT': 'Ask the harbour office.',
  'RESPONSE_WATERMARK': null,
  'A_FIELD_FROM_A_LATER_SERVER': 3,
};

/// The models config as a 0.13.5 server answers `GET /api/v1/configs/models`
/// (`routers/configs.py` `ModelsConfigForm`), with invented values: the two
/// lists are comma-joined strings, stored as sent.
Map<String, Object?> _models({
  Object? defaults = 'model-lark, model-wren,,model-lark',
  Object? pinned,
}) => {
  'DEFAULT_MODELS': defaults,
  'DEFAULT_PINNED_MODELS': pinned,
  'MODEL_ORDER_LIST': ['model-wren', 'model-lark'],
  'DEFAULT_MODEL_METADATA': {
    'capabilities': {'vision': true},
  },
  'DEFAULT_MODEL_PARAMS': {'temperature': 0.4},
};

void main() {
  test('the settings shown are the ones the read holds, in order, a switch '
      'as a bool, null text as empty and a model list as ids, each read of '
      'its own object', () {
    // The admin config and the models config are separate objects.
    check(openWebUiAdminSettingObject('ENABLE_NOTES'))
        .equals(OpenWebUiAdminSettingsObject.config);
    check(openWebUiAdminSettingObject('DEFAULT_MODELS'))
        .equals(OpenWebUiAdminSettingsObject.models);
    check(openWebUiAdminSettingObject('DEFAULT_PINNED_MODELS'))
        .equals(OpenWebUiAdminSettingsObject.models);
    final shown = openWebUiAdminSettingsShown(_config());
    check(shown.keys).deepEquals([
      for (final key in openWebUiAdminSettingKinds.keys)
        if (openWebUiAdminSettingObject(key) ==
            OpenWebUiAdminSettingsObject.config)
          key,
    ]);
    check(shown['ENABLE_SIGNUP']).equals(false);
    check(shown['ADMIN_EMAIL']).equals('');
    check(shown['PENDING_USER_OVERLAY_TITLE']).equals('');
    check(shown['PENDING_USER_OVERLAY_CONTENT'])
        .equals('Ask the harbour office.');
    // A limit as its number, or empty for none, whether the server holds
    // null (the character limits) or '' (the folder file count).
    check(shown['SKILL_PREVIEW_MAX_CHARS']).equals('2000');
    check(shown['SKILL_CONTENT_MAX_CHARS']).equals('');
    check(shown['FOLDER_MAX_FILE_COUNT']).equals('');
    check(shown['CHANNEL_MODEL_RESPONSE_MODE']).equals('thread');
    // An older server without a field: not shown, so never drawn or sent.
    check(
      openWebUiAdminSettingsShown(_config()..remove('DEFAULT_GROUP_ID')).keys,
    ).not((it) => it.contains('DEFAULT_GROUP_ID'));
    // A model list split on commas, trimmed, empties dropped, each id once
    // (first place kept); null is none. Neither object shows the other's.
    final models = openWebUiAdminSettingsShown(_models());
    check(models.keys).deepEquals(['DEFAULT_MODELS', 'DEFAULT_PINNED_MODELS']);
    check(models['DEFAULT_MODELS']! as List)
        .deepEquals(['model-lark', 'model-wren']);
    check(models['DEFAULT_PINNED_MODELS']! as List).isEmpty();
  });

  test(
    'a value is refused before sending when it is not a setting Conduit '
    'edits, not of its kind, a role or mode the server skips, a limit '
    'that is not a whole number above 0, or an address it would not read',
    () {
      final cases = <(String, Object), OpenWebUiAdminSettingProblem?>{
        ('ENABLE_SIGNUP', true): null,
        ('ENABLE_SIGNUP', 'true'): OpenWebUiAdminSettingProblem.wrongKind,
        ('DEFAULT_USER_ROLE', 'user'): null,
        ('DEFAULT_USER_ROLE', 'Admin'): OpenWebUiAdminSettingProblem.role,
        ('DEFAULT_USER_ROLE', false): OpenWebUiAdminSettingProblem.wrongKind,
        ('DEFAULT_GROUP_ID', ''): null,
        ('ADMIN_EMAIL', ''): null,
        ('ADMIN_EMAIL', 'office@example.test'): null,
        ('ADMIN_EMAIL', 'harbour office'): OpenWebUiAdminSettingProblem.email,
        ('TOOL_OUTPUT_MAX_CHARS', ''): null,
        ('TOOL_OUTPUT_MAX_CHARS', ' 4000 '): null,
        ('TOOL_OUTPUT_MAX_CHARS', '0'): OpenWebUiAdminSettingProblem.number,
        ('TOOL_OUTPUT_MAX_CHARS', '-5'): OpenWebUiAdminSettingProblem.number,
        ('TOOL_OUTPUT_MAX_CHARS', '1.5'): OpenWebUiAdminSettingProblem.number,
        ('TOOL_OUTPUT_MAX_CHARS', '4k'): OpenWebUiAdminSettingProblem.number,
        ('TOOL_OUTPUT_MAX_CHARS', '99999999999999999999'):
            OpenWebUiAdminSettingProblem.number,
        ('FOLDER_MAX_FILE_COUNT', '0'): OpenWebUiAdminSettingProblem.number,
        ('CHANNEL_MODEL_RESPONSE_MODE', 'channel'): null,
        ('CHANNEL_MODEL_RESPONSE_MODE', 'Thread'):
            OpenWebUiAdminSettingProblem.responseMode,
        ('WEBUI_URL', ''): null,
        ('ENABLE_ENCRYPTED_CHANNELS', 'false'):
            OpenWebUiAdminSettingProblem.wrongKind,
        ('DEFAULT_MODELS', <String>['model-lark']): null,
        ('DEFAULT_MODELS', <String>[]): null,
        ('DEFAULT_PINNED_MODELS', <String>['model,lark']):
            OpenWebUiAdminSettingProblem.modelId,
        ('DEFAULT_MODELS', <String>[' ']): OpenWebUiAdminSettingProblem.modelId,
        ('DEFAULT_MODELS', 'model-lark'):
            OpenWebUiAdminSettingProblem.wrongKind,
        ('ENABLE_MFA', false): OpenWebUiAdminSettingProblem.unknownKey,
        ('I18N', ''): OpenWebUiAdminSettingProblem.unknownKey,
      };
      for (final MapEntry(key: (key, value), value: problem) in cases.entries) {
        check(
          because: '$key = $value',
          openWebUiAdminSettingProblem(key, value),
        ).equals(problem);
      }
    },
  );

  test('a save is refused for the changed settings the fresh read holds '
      'another value for, and only those', () {
    final fresh = _config(signup: true, role: 'pending');
    // Sign-ups changed elsewhere; the role, also changed here, did not.
    check(
      openWebUiAdminSettingsChangedElsewhere({
        'ENABLE_SIGNUP': false,
        'DEFAULT_USER_ROLE': 'pending',
      }, fresh),
    ).deepEquals({'ENABLE_SIGNUP'});
    // A field the admin didn't change, changed elsewhere: not a refusal.
    check(
      openWebUiAdminSettingsChangedElsewhere(
        {'DEFAULT_USER_ROLE': 'pending'},
        {...fresh, 'JWT_EXPIRES_IN': '1d', 'ENABLE_CHANNELS': false},
      ),
    ).isEmpty();
    // Null and empty text are the same value shown.
    check(openWebUiAdminSettingsChangedElsewhere({'ADMIN_EMAIL': ''}, fresh))
        .isEmpty();
    // A model list compares as the ids shown, in order.
    check(
      openWebUiAdminSettingsChangedElsewhere({
        'DEFAULT_MODELS': ['model-lark', 'model-wren'],
        'DEFAULT_PINNED_MODELS': <String>[],
      }, _models()),
    ).isEmpty();
    check(
      openWebUiAdminSettingsChangedElsewhere({
        'DEFAULT_MODELS': ['model-wren', 'model-lark'],
      }, _models()),
    ).deepEquals({'DEFAULT_MODELS'});
  });

  test('a save carries every field of the fresh read but the two-step policy '
      'and the translations, with only the changed settings replaced', () {
    final fresh = _config();
    final body = openWebUiAdminConfigBody(fresh, {
      'ENABLE_SIGNUP': true,
      'DEFAULT_USER_ROLE': 'user',
      'DEFAULT_GROUP_ID': ' g-crew ',
      'ADMIN_EMAIL': ' office@example.test ',
      'PENDING_USER_OVERLAY_CONTENT': '',
      'ENABLE_CHANNELS': false,
      'CHANNEL_MODEL_RESPONSE_MODE': 'channel',
      'SKILL_PREVIEW_MAX_CHARS': '',
      'TOOL_OUTPUT_MAX_CHARS': ' 4000 ',
      'FOLDER_MAX_FILE_COUNT': '12',
      'WEBUI_URL': '',
      'RESPONSE_WATERMARK': '',
    });
    final untouched = {
      for (final MapEntry(:key, :value) in fresh.entries)
        if (!{
          'ENABLE_MFA',
          'MFA_ALLOW_OAUTH_BYPASS',
          'MFA_ALLOW_TRUSTED_HEADER_BYPASS',
          'I18N',
          'ENABLE_SIGNUP',
          'DEFAULT_USER_ROLE',
          'DEFAULT_GROUP_ID',
          'ADMIN_EMAIL',
          'PENDING_USER_OVERLAY_CONTENT',
          'ENABLE_CHANNELS',
          'CHANNEL_MODEL_RESPONSE_MODE',
          'SKILL_PREVIEW_MAX_CHARS',
          'TOOL_OUTPUT_MAX_CHARS',
          'FOLDER_MAX_FILE_COUNT',
          'WEBUI_URL',
          'RESPONSE_WATERMARK',
        }.contains(key))
          key: value,
    };
    check(body).deepEquals({
      ...untouched,
      'ENABLE_SIGNUP': true,
      'DEFAULT_USER_ROLE': 'user',
      'DEFAULT_GROUP_ID': 'g-crew',
      'ADMIN_EMAIL': 'office@example.test',
      // Empty text goes back to the server's own.
      'PENDING_USER_OVERLAY_CONTENT': null,
      'ENABLE_CHANNELS': false,
      'CHANNEL_MODEL_RESPONSE_MODE': 'channel',
      // A limit as a number (the server takes no string for the character
      // limits), or null for none.
      'SKILL_PREVIEW_MAX_CHARS': null,
      'TOOL_OUTPUT_MAX_CHARS': 4000,
      'FOLDER_MAX_FILE_COUNT': 12,
      // The server takes no null for its address.
      'WEBUI_URL': '',
      'RESPONSE_WATERMARK': null,
    });
    // The models config's: every key of the read, a changed list
    // comma-joined (trimmed, each id once).
    check(
      openWebUiAdminConfigBody(_models(), {
        'DEFAULT_PINNED_MODELS': [' model-wren ', 'model-heron', 'model-wren'],
        'DEFAULT_MODELS': <String>[],
      }),
    ).deepEquals({
      'DEFAULT_MODELS': '',
      'DEFAULT_PINNED_MODELS': 'model-wren,model-heron',
      'MODEL_ORDER_LIST': ['model-wren', 'model-lark'],
      'DEFAULT_MODEL_METADATA': {
        'capabilities': {'vision': true},
      },
      'DEFAULT_MODEL_PARAMS': {'temperature': 0.4},
    });
  });

  test('no save ever holds a two-step policy field, whatever was read or '
      'asked, so none can change the policy and sign everyone out', () {
    final changes = <Map<String, Object>>[
      {},
      {'ENABLE_SIGNUP': true},
      {'SHOW_ADMIN_DETAILS': false, 'DEFAULT_USER_ROLE': 'admin'},
    ];
    for (final c in changes) {
      final body = openWebUiAdminConfigBody(_config(), c);
      check(body.keys.toSet().intersection(openWebUiAdminConfigMfaKeys))
          .isEmpty();
    }
    for (final key in openWebUiAdminConfigMfaKeys) {
      check(
        because: key,
        () => openWebUiAdminConfigBody(_config(), {key: false}),
      ).throws<ArgumentError>();
    }
  });

  test(
    'after a save, the changed settings the read after does not hold as '
    'sent are named: a role the server skipped, an email it did not keep',
    () {
      final changes = <String, Object>{
        'ENABLE_SIGNUP': true,
        'DEFAULT_USER_ROLE': 'user',
        'ADMIN_EMAIL': ' office@example.test ',
        'PENDING_USER_OVERLAY_TITLE': '',
      };
      final stored = _config(
        signup: true,
        role: 'user',
        email: 'office@example.test',
      );
      check(openWebUiAdminSettingsNotAsSent(changes, stored)).isEmpty();
      check(
        openWebUiAdminSettingsNotAsSent(changes, {
          ...stored,
          'DEFAULT_USER_ROLE': 'pending',
          'ADMIN_EMAIL': null,
        }),
      ).deepEquals({'DEFAULT_USER_ROLE', 'ADMIN_EMAIL'});
      // Text is sent as typed (only an email and a group id are trimmed), so
      // a title with outer spaces is not as sent when the server holds it
      // trimmed; an email or a group id typed with them is.
      check(
        openWebUiAdminSettingsNotAsSent(
          {
            'PENDING_USER_OVERLAY_TITLE': ' Welcome ',
            'ADMIN_EMAIL': ' office@example.test ',
            'DEFAULT_GROUP_ID': ' g-crew ',
          },
          {
            ...stored,
            'PENDING_USER_OVERLAY_TITLE': 'Welcome',
            'DEFAULT_GROUP_ID': 'g-crew',
          },
        ),
      ).deepEquals({'PENDING_USER_OVERLAY_TITLE'});
      // A limit is as sent when the server holds its number, or none for
      // empty in either form; the address when it holds it as typed.
      check(
        openWebUiAdminSettingsNotAsSent(
          {
            'TOOL_OUTPUT_MAX_CHARS': ' 0400 ',
            'SKILL_PREVIEW_MAX_CHARS': '',
            'FOLDER_MAX_FILE_COUNT': '',
            'WEBUI_URL': '',
            'VIEW_CHAT_MAX_CHARS': '9000',
          },
          {
            ...stored,
            'TOOL_OUTPUT_MAX_CHARS': 400,
            'SKILL_PREVIEW_MAX_CHARS': null,
            'FOLDER_MAX_FILE_COUNT': '',
            'WEBUI_URL': '',
            'VIEW_CHAT_MAX_CHARS': null,
          },
        ),
      ).deepEquals({'VIEW_CHAT_MAX_CHARS'});
      // A model list is as sent when it reads back as the same ids.
      final lists = <String, Object>{
        'DEFAULT_MODELS': ['model-heron'],
        'DEFAULT_PINNED_MODELS': ['model-wren'],
      };
      check(
        openWebUiAdminSettingsNotAsSent(
          lists,
          _models(defaults: 'model-heron', pinned: 'model-wren,'),
        ),
      ).isEmpty();
      check(
        openWebUiAdminSettingsNotAsSent(lists, _models(pinned: 'model-wren')),
      ).deepEquals({'DEFAULT_MODELS'});
    },
  );
}
