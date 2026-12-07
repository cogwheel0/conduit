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
  'ENABLE_CHANNELS': true,
  'FOLDER_MAX_FILE_COUNT': '',
  'PENDING_USER_OVERLAY_TITLE': null,
  'PENDING_USER_OVERLAY_CONTENT': 'Ask the harbour office.',
  'RESPONSE_WATERMARK': null,
  'A_FIELD_FROM_A_LATER_SERVER': 3,
};

void main() {
  test('the settings shown are the ones the read holds, in order, a switch '
      'as a bool and null text as empty', () {
    final shown = openWebUiAdminSettingsShown(_config());
    check(shown.keys).deepEquals(openWebUiAdminSettingKinds.keys);
    check(shown['ENABLE_SIGNUP']).equals(false);
    check(shown['ADMIN_EMAIL']).equals('');
    check(shown['PENDING_USER_OVERLAY_TITLE']).equals('');
    check(shown['PENDING_USER_OVERLAY_CONTENT'])
        .equals('Ask the harbour office.');
    // An older server without a field: not shown, so never drawn or sent.
    check(
      openWebUiAdminSettingsShown(_config()..remove('DEFAULT_GROUP_ID')).keys,
    ).not((it) => it.contains('DEFAULT_GROUP_ID'));
  });

  test('a value is refused before sending when it is not a setting Conduit '
      'edits, not of its kind, a role the server skips or an address it '
      'would not read', () {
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
      ('ENABLE_MFA', false): OpenWebUiAdminSettingProblem.unknownKey,
      ('I18N', ''): OpenWebUiAdminSettingProblem.unknownKey,
    };
    for (final MapEntry(key: (key, value), value: problem) in cases.entries) {
      check(
        because: '$key = $value',
        openWebUiAdminSettingProblem(key, value),
      ).equals(problem);
    }
  });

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
    },
  );
}
