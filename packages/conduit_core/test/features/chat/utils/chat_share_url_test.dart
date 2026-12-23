import 'package:checks/checks.dart';
import 'package:conduit_core/features/chat/providers/chat_providers.dart';
import 'package:conduit_core/features/chat/utils/chat_share_url.dart';
import 'package:test/test.dart';

void main() {
  group('buildChatShareUrl', () {
    test('builds Open WebUI share URL from server origin', () {
      final url = buildChatShareUrl(
        serverUrl: 'https://example.com',
        shareId: 'abc123',
      );

      check(url).equals('https://example.com/s/abc123');
    });

    test('keeps the server\'s port and path, and no query', () {
      final url = buildChatShareUrl(
        serverUrl: 'http://localhost:3000/api?x=1',
        shareId: 'chat share',
      );

      check(url).equals('http://localhost:3000/api/s/chat%20share');
    });

    test('a link it builds is read back as one on the same server', () {
      for (final server in [
        'https://example.com',
        'https://example.com/webui/',
        'https://example.com/apps//webui',
      ]) {
        final link = parseSharedChatLink(
          buildChatShareUrl(serverUrl: server, shareId: 'abc123'),
        )!;
        check(link.shareId).equals('abc123');
        check(link.isOn(server)).isTrue();
        check(link.isOn('https://example.com/other'))
            .equals(server == 'https://example.com');
      }
    });

    test('rejects empty share ids', () {
      check(
        () => buildChatShareUrl(serverUrl: 'https://example.com', shareId: ' '),
      ).throws<FormatException>();
    });
  });
}
