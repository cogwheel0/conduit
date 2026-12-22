import 'package:conduit_core/network/openwebui_file_link.dart';
import 'package:test/test.dart';

void main() {
  const root = 'https://owui.example.test';
  const based = 'https://owui.example.test:8443/chat/';

  for (final (link, server, id) in <(String, String?, String?)>[
    ('/api/v1/files/f-42/content', root, 'f-42'),
    ('/api/v1/files/f_42', root, 'f_42'),
    (' /api/v1/files/f-42/content?attachment=true ', root, 'f-42'),
    ('/api/v1/files/f-42/content', based, 'f-42'),
    ('$root/api/v1/files/f-42/content', root, 'f-42'),
    ('HTTPS://OWUI.example.test:443/api/v1/files/f-42', '$root/', 'f-42'),
    ('${based}api/v1/files/f-42/content', based, 'f-42'),
    // The server's address, with one part of it changed.
    ('http://owui.example.test/api/v1/files/f-42/content', root, null),
    ('https://owui.example.test:8443/api/v1/files/f-42/content', root, null),
    ('https://owui.example.test:8443/api/v1/files/f-42/content', based, null),
    ('https://owui.example.test:8443/chatter/api/v1/files/f', based, null),
    ('https://files.example.test/api/v1/files/f-42/content', root, null),
    ('https://owui.example.test@files.example.test/api/v1/files/f', root, null),
    ('https://me@owui.example.test/api/v1/files/f-42', root, null),
    // Other sites and schemes written to look like a path.
    ('//files.example.test/api/v1/files/f-42/content', root, null),
    (r'/\files.example.test/api/v1/files/f-42/content', root, null),
    ('file:///api/v1/files/f-42/content', root, null),
    // Other paths of the server, and ids that are not one.
    ('/api/v1/files/f-42/content/html', root, null),
    ('/api/v1/files/f-42/process/status', root, null),
    ('/api/v1/files/../users/content', root, null),
    ('/api/v1/files/..%2Fusers/content', root, null),
    ('/api/v1/files//content', root, null),
    ('/other/api/v1/files/f-42/content', root, null),
    ('api/v1/files/f-42/content', root, null),
    ('/api/v1/files/${'a' * 129}', root, null),
    ('$root/api/v1/files/f-42/content', null, null),
  ]) {
    test('$link on $server', () {
      expect(openWebUiLinkedFileId(link, serverUrl: server), id);
    });
  }
}
