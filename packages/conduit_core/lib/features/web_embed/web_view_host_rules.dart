/// What keeps a web view that shows someone else's page to the hosts it may
/// reach, below the page's own policy, which WebKit does not ask for every
/// connection.
library;

/// WebKit content rules (a rule list's JSON, decoded) under which a page loads
/// from [hosts] and [frameHosts] and nowhere else: no host at all without any.
///
/// Hosts are as an MCP app declares them, `https://tides.example`,
/// `https://*.tides.example` or `wss://tides.example:8443`. A rule goes by host
/// and port; the page's policy narrows it to the scheme and the kind of load.
/// One that is not written so stays blocked.
///
/// The site shown in a frame of [frameHosts] loads what it likes, as anywhere:
/// with any of them, loads inside frames are not held.
///
/// A window is not blocked, as it is no load: the host is asked for it.
List<Map<String, Map<String, Object>>> webViewHostRules({
  Iterable<String> hosts = const [],
  Iterable<String> frameHosts = const [],
}) {
  Map<String, Map<String, Object>> rule(
    String type,
    String address, [
    Map<String, Object> only = const {},
  ]) => {
    'trigger': {
      'url-filter': address,
      'url-filter-is-case-sensitive': false,
      ...only,
    },
    'action': {'type': type},
  };

  final allowed = {
    for (final host in [...hosts, ...frameHosts]) ?_hostPattern(host),
  };
  return [
    // WebKit takes no `|` in an address.
    for (final scheme in _schemes)
      rule('block', scheme, const {'resource-type': _everyLoad}),
    for (final host in allowed)
      for (final scheme in _schemes)
        rule('ignore-previous-rules', '$scheme$host'),
    if (frameHosts.isNotEmpty)
      rule('ignore-previous-rules', '.*', const {
        'load-context': ['child-frame'],
      }),
  ];
}

const _schemes = ['^https?://', '^wss?://'];

/// Every kind but `popup`. What a page has the web view do ahead of a load
/// counts as `raw`.
const _everyLoad = [
  'document',
  'font',
  'image',
  'media',
  'raw',
  'script',
  'style-sheet',
  'svg-document',
];

String? _hostPattern(String declared) {
  final match = _declaredHost.firstMatch(declared.trim().toLowerCase());
  if (match == null) return null;
  final [scheme!, wildcard, host!, port] = match.groups([1, 2, 3, 4]);
  final number = port == null ? null : int.parse(port);
  final standard = scheme.endsWith('s') ? 443 : 80;
  return [
    if (wildcard != null) r'[^/]*\.',
    host.replaceAllMapped(RegExp(r'[.\[\]]'), (special) => '\\${special[0]}'),
    // An address leaves its scheme's own port out.
    if (number != null && number != standard) ':$number',
    '/',
  ].join();
}

final _declaredHost = RegExp(
  r'^(https?|wss?)://(\*\.)?([a-z0-9.-]+|\[[a-f0-9:]+\])(?::([0-9]{1,5}))?/?$',
);
