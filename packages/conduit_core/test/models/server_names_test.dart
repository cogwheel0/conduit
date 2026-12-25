import 'package:checks/checks.dart';
import 'package:conduit_core/features/librechat/models/librechat_account.dart';
import 'package:conduit_core/features/librechat/models/librechat_server.dart';
import 'package:conduit_core/auth/openwebui_account_summaries.dart';
import 'package:conduit_core/models/openwebui_registry.dart';
import 'package:conduit_core/models/server_config.dart';
import 'package:conduit_core/models/server_names.dart';
import 'package:conduit_core/providers/app_providers.dart';
import 'package:test/test.dart';

typedef _Server = ({String? name, List<String> urls});

/// A server's name, if it has one, and its addresses.
_Server _at(String url, {String? name, String? also}) =>
    (name: name, urls: [url, ?also]);

/// What each saved server is called wherever servers are listed.
void main() {
  List<OpenWebUiServer> saved(List<_Server> servers) => [
    for (final (index, server) in servers.indexed)
      OpenWebUiServer(
        id: 'server-$index',
        name: server.name ?? '',
        endpoints: [
          for (final (route, url) in server.urls.indexed)
            OpenWebUiEndpoint(id: 'route-$index-$route', url: url),
        ],
      ),
  ];

  for (final (what, servers, names) in <(String, List<_Server>, List<String>)>[
    (
      'the host of its first address',
      [_at('http://10.0.0.2:3000', also: 'https://b.io')],
      ['10.0.0.2'],
    ),
    // Connecting named the server after the address it was reached at, and
    // that name outlived the address.
    (
      'the address it has, not the one it was named after',
      [
        _at('http://100.64.0.7:8080', name: '100.64.0.3'),
        _at('http://[fd7a:115c:a1e0::7]:8080', name: 'fd7a:115c:a1e0::3'),
      ],
      ['100.64.0.7', 'fd7a:115c:a1e0::7'],
    ),
    (
      'one of its addresses it was named after',
      [
        _at(
          'http://192.168.1.5:3000',
          also: 'https://chat.example.com',
          name: 'chat.example.com',
        ),
      ],
      ['chat.example.com'],
    ),
    (
      'a name that is no host, whatever the addresses',
      [
        _at('http://10.0.0.2:3000', name: 'Home Lab'),
        _at('http://10.0.0.2:8080', name: 'Home'),
      ],
      ['Home Lab', 'Home'],
    ),
    (
      'a word it was named, though it reads like a host',
      [_at('http://10.0.0.2:3000', name: 'lab')],
      ['lab'],
    ),
    (
      'the path too, where another has the same host',
      [
        _at('https://nas.example/chat-a/', name: 'nas.example'),
        _at('https://nas.example/chat-b', name: 'nas.example'),
      ],
      ['nas.example:443/chat-a', 'nas.example:443/chat-b'],
    ),
    (
      'the port too, where another has the same host',
      [
        _at('http://10.0.0.2:3000', name: '10.0.0.2'),
        _at('http://10.0.0.2:8080', name: '10.0.0.2'),
        _at('https://chat.example.com', name: 'chat.example.com'),
      ],
      ['10.0.0.2:3000', '10.0.0.2:8080', 'chat.example.com'],
    ),
    (
      'the host alone, where the other on it has a name of its own',
      [
        _at('http://10.0.0.2:3000', name: 'Home Lab'),
        _at('http://10.0.0.2:8080', name: '10.0.0.2'),
      ],
      ['Home Lab', '10.0.0.2'],
    ),
    (
      'the port of the address it is named after',
      [
        _at(
          'https://chat.example.com',
          also: 'http://10.0.0.2:3000',
          name: '10.0.0.2',
        ),
        _at('http://10.0.0.2:8080'),
      ],
      ['10.0.0.2:3000', '10.0.0.2:8080'],
    ),
    (
      'the scheme\'s port, and an IPv6 host in brackets',
      [
        _at('http://nas.example'),
        _at('https://nas.example'),
        _at('http://[fd00::2]:3000'),
        _at('http://[fd00::2]:8080'),
      ],
      ['nas.example:80', 'nas.example:443', '[fd00::2]:3000', '[fd00::2]:8080'],
    ),
  ]) {
    test('a server is called $what', () {
      final all = saved(servers);
      check([
        for (final server in all) serverDisplayName(server, others: all),
      ]).deepEquals(names);
    });
  }

  group('the server an account config reaches', () {
    ServerConfig config(String name, String url) =>
        ServerConfig(id: 'account', name: name, url: url);
    List<OpenWebUiAccountEntry> listing(OpenWebUiServer server) => [
      OpenWebUiAccountEntry(
        account: OpenWebUiAccount(id: 'account', serverId: server.id),
        server: server,
        summary: const OpenWebUiAccountSummary(),
        isActive: true,
        hasSession: true,
      ),
    ];

    // A config carries only the route in use. Whether the name connecting
    // gave the server is still the host of one of its routes takes the rest.
    test('is called what the account list calls its server', () {
      final listed = saved([
        _at(
          'http://lan.example',
          also: 'http://100.64.0.7:8080',
          name: 'lan.example',
        ),
      ]).single;
      check(
        configServerDisplayName(
          config('lan.example', 'http://100.64.0.7:8080'),
          listing(listed),
        ),
      ).equals('lan.example');
    });

    test('goes by the address it reaches until the account is listed', () {
      final edited = config('100.64.0.3', 'http://100.64.0.7:8080');
      check(configServerDisplayName(edited, null)).equals('100.64.0.7');
      check(configServerDisplayName(edited, const [])).equals('100.64.0.7');
      check(
        configServerDisplayName(config('Home Lab', 'http://10.0.0.2'), null),
      ).equals('Home Lab');
    });
  });

  test('an address that can\'t be read stays as it is', () {
    check(serverAddressInFull('http://[nas')).equals('http://[nas');
  });

  test('a server is known only by its address when its name is a host', () {
    check([
      for (final server in saved([
        _at('http://127.0.0.1', name: '127.0.0.1'),
        _at('https://chat.example.com'),
        _at('http://10.0.0.2', name: 'Home Lab'),
        _at('http://10.0.0.2', name: 'lab'),
      ]))
        serverIsKnownOnlyByAddress(server),
    ]).deepEquals([true, true, false, false]);
  });

  for (final (what, servers, names) in <(String, List<_Server>, List<String>)>[
    (
      'its title, also for two accounts on it',
      [
        _at('http://10.0.0.2:3080', name: 'Harbour'),
        _at('http://10.0.0.2:3080', name: 'Harbour'),
      ],
      ['Harbour', 'Harbour'],
    ),
    (
      'its host, where its title is only what every LibreChat is called',
      [
        _at('http://10.0.0.2:3080', name: 'LibreChat'),
        _at('http://10.0.0.2:3080', name: ' LIBRECHAT '),
        _at('https://chat.example.com', name: 'LibreChat at Home'),
      ],
      ['10.0.0.2', '10.0.0.2', 'LibreChat at Home'],
    ),
    (
      'its host and port, where two such titles at one host differ in case',
      [
        _at('http://10.0.0.2:3080', name: 'LibreChat'),
        _at('http://10.0.0.2:3081', name: 'Librechat'),
      ],
      ['10.0.0.2:3080', '10.0.0.2:3081'],
    ),
    (
      'its host, where another has the same title or it has none',
      [
        _at('http://10.0.0.2:3080', name: 'LibreChat'),
        _at('https://chat.example.com', name: 'LibreChat'),
        _at('https://librechat.example.com'),
      ],
      ['10.0.0.2', 'chat.example.com', 'librechat.example.com'],
    ),
    (
      'its host and port, where that is the same too',
      [
        _at('http://10.0.0.2:3080', name: 'LibreChat'),
        _at('http://10.0.0.2:3081', name: 'LibreChat'),
        _at('http://10.0.0.2:3082', name: 'Lab'),
      ],
      ['10.0.0.2:3080', '10.0.0.2:3081', 'Lab'],
    ),
    (
      'its host and port, where that host is the title of another',
      [
        _at('http://a.example', name: 'LibreChat'),
        _at('http://b.example', name: 'LibreChat'),
        _at('http://c.example', name: 'a.example'),
      ],
      ['a.example:80', 'b.example', 'a.example'],
    ),
    (
      'its path too, where they share a port',
      [
        _at('https://nas.example/chat-a', name: 'LibreChat'),
        _at('https://nas.example/chat-b', name: 'LibreChat'),
      ],
      ['nas.example:443/chat-a', 'nas.example:443/chat-b'],
    ),
  ]) {
    test('a LibreChat server is called $what', () {
      final accounts = [
        for (final (index, server) in servers.indexed)
          LibreChatAccount(
            id: '${LibreChatAccount.idPrefix}$index',
            server: LibreChatServer(baseUrl: server.urls.single),
            userId: 'user-$index',
            serverTitle: server.name,
          ),
      ];
      check([
        for (final account in accounts)
          libreChatServerName(account, accounts: accounts),
      ]).deepEquals(names);
    });
  }
}
