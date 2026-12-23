import 'dart:convert';
import 'dart:io';

import 'package:checks/checks.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/network/server_origin.dart';
import 'package:conduit_core/services/api_service.dart';
import 'package:conduit_core/services/worker_manager.dart';
import 'package:conduit_core/utils/model_icon_utils.dart';
import 'package:conduit_core/utils/user_avatar_utils.dart';
import 'package:test/test.dart';

/// What each caller makes of an address the server gives without its host,
/// and where that is under the server's own address.
final _callers = <(String, String? Function(ApiService), String)>[
  (
    'a model\'s picture',
    (api) => buildModelAvatarUrl(api, 'harbour/tern 8b'),
    '/api/v1/models/model/profile/image?id=harbour%2Ftern+8b',
  ),
  (
    'a person\'s picture',
    (api) => resolveUserProfileImageUrl(api, '/api/v1/users/u1/profile/image'),
    '/api/v1/users/u1/profile/image',
  ),
  (
    'a person\'s picture without a leading slash',
    (api) => resolveUserProfileImageUrl(api, 'user.png'),
    '/user.png',
  ),
  (
    'the signed-in person\'s picture',
    (api) =>
        resolveUserAvatarUrlForUser(api, {'profile_image_url': '/user.png'}),
    '/user.png',
  ),
];

void main() {
  for (final (url, root) in [
    ('https://example.com', 'https://example.com'),
    ('http://example.com:8080/', 'http://example.com:8080'),
    ('https://example.com/webui', 'https://example.com/webui'),
    ('https://example.com/apps/webui/', 'https://example.com/apps/webui'),
  ]) {
    final api = ApiService(
      serverConfig: ServerConfig(id: 's', name: 'S', url: url),
      workerManager: WorkerManager(),
    );
    for (final (name, address, path) in _callers) {
      test('$name on $url', () {
        final picture = address(api);
        check(picture).equals('$root$path');
        // So it still gets the account's sign-in.
        check(imageUrlIsServerOrigin(url, picture!)).isTrue();
      });
    }

    test('another site\'s picture on $url stays another site\'s', () {
      for (final (raw, full) in [
        ('https://cdn.test/a.png', 'https://cdn.test/a.png'),
        ('HTTPS://cdn.test/a.png', 'HTTPS://cdn.test/a.png'),
        ('//cdn.test/a.png', '${Uri.parse(url).scheme}://cdn.test/a.png'),
      ]) {
        final picture = resolveUserProfileImageUrl(api, raw);
        check(picture).equals(full);
        check(imageUrlIsServerOrigin(url, picture!)).isFalse();
      }
    });
  }

  final shared =
      jsonDecode(File('test/fixtures/server_address.json').readAsStringSync())
          as Map<String, dynamic>;
  for (final c in (shared['cases'] as List).cast<Map<String, dynamic>>()) {
    test('shared case: ${c['name']}', () {
      check(joinServerAddress(c['server'] as String, c['path'] as String))
          .equals(c['url'] as String);
    });
  }

  test('without a usable server there is no full address', () {
    for (final server in [null, '', 'not a url', 'file:///tmp']) {
      check(joinServerAddress(server, '/user.png')).isNull();
    }
    check(resolveUserProfileImageUrl(null, 'user.png')).equals('/user.png');
  });
}
