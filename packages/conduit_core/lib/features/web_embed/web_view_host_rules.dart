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
/// The page of a frame at one of [frameHosts] loads from anywhere, as it does in
/// a browser, but for frames of its own: a frame has no address yet while its
/// page loads, and is held like one the app makes. The app's own page has none
/// of these addresses (`about:srcdoc`), nor has a frame it writes.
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

  final sites = {for (final host in frameHosts) ?_hostPattern(host)};
  final allowed = {for (final host in hosts) ?_hostPattern(host), ...sites};
  return [
    // WebKit takes no `|` in an address.
    for (final scheme in _schemes)
      rule('block', scheme, const {'resource-type': _everyLoad}),
    for (final host in allowed)
      for (final scheme in _schemes)
        rule('ignore-previous-rules', '$scheme$host'),
    if (sites.isNotEmpty)
      // WebKit drops a key it does not know, which would leave every frame
      // free. It has this one since iOS 16.0 and macOS 13.0 at the latest.
      rule('ignore-previous-rules', '.*', {
        'load-context': const ['child-frame'],
        'if-frame-url': [for (final site in sites) '^https?://$site'],
      }),
  ];
}

const _schemes = ['^https?://', '^wss?://'];

/// WebKit content rules that keep plain http from a page, as iOS and macOS do by
/// themselves. The app's bundle lifts that for every web view, as a server at home
/// often has no https and its sign-in page opens in one: each view that is not a
/// sign-in's takes these instead. With [only], they hold where that trigger does.
///
/// `plain_http.json` has them for every UI, with addresses each was tried with.
List<Map<String, Map<String, Object>>> plainHttpRules({
  Map<String, Object> only = const {},
}) => [
  for (final scheme in const ['http', 'ws']) ...[
    {
      'trigger': {'url-filter': '^$scheme://', ...only},
      'action': const {'type': 'block'},
    },
    for (final host in _withoutTheKey)
      {
        'trigger': {'url-filter': '^$scheme://$host(:[0-9]+)?/', ...only},
        'action': const {'type': 'ignore-previous-rules'},
      },
  ],
];

/// The hosts that plain http may go to all the same, as patterns: names without a
/// dot, `.local` ones, this device, and the private and link-local addresses.
const _withoutTheKey = [
  '[^.:/?#@]+',
  r'[^:/?#@]+\.local',
  r'127\.[0-9]+\.[0-9]+\.[0-9]+',
  r'10\.[0-9]+\.[0-9]+\.[0-9]+',
  r'172\.1[6-9]\.[0-9]+\.[0-9]+',
  r'172\.2[0-9]\.[0-9]+\.[0-9]+',
  r'172\.3[01]\.[0-9]+\.[0-9]+',
  r'192\.168\.[0-9]+\.[0-9]+',
  r'169\.254\.[0-9]+\.[0-9]+',
  r'\[::1\]',
  r'\[f[cd][0-9a-f][0-9a-f]:[0-9a-f:]*\]',
  r'\[fe[89ab][0-9a-f]:[0-9a-f:]*\]',
];

/// [webViewHostRules] and [plainHttpRules] as one list, for a web view that takes no
/// more. In a list the last rule that takes an address decides, so plain http is
/// blocked again after each rule that lets a host through.
List<Map<String, Map<String, Object>>> webViewHostRulesWithoutPlainHttp({
  Iterable<String> hosts = const [],
  Iterable<String> frameHosts = const [],
}) {
  final sites = {for (final host in frameHosts) ?_hostPattern(host)};
  final again = {
    for (final host in [...hosts, ...frameHosts])
      if (!_isLetThrough(host)) ?_hostPattern(host),
  };
  return [
    ...webViewHostRules(hosts: hosts, frameHosts: frameHosts),
    for (final host in again)
      for (final scheme in const ['http', 'ws'])
        {
          'trigger': {'url-filter': '^$scheme://$host'},
          'action': const {'type': 'block'},
        },
    if (sites.isNotEmpty)
      ...plainHttpRules(
        only: {
          'load-context': const ['child-frame'],
          'if-frame-url': [for (final site in sites) '^https?://$site'],
        },
      ),
  ];
}

/// Whether plain http may go to the [declared] host all the same.
bool _isLetThrough(String declared) {
  final read = _readDeclared(declared);
  if (read == null) return false;
  final host = read.under ? 'a.${read.host}' : read.host;
  return _withoutTheKey.any((it) => RegExp('^(?:$it)\$').hasMatch(host));
}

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
  final read = _readDeclared(declared);
  if (read == null) return null;
  return [
    if (read.under) r'[^/]*\.',
    read.host.replaceAllMapped(
      RegExp(r'[.\[\]]'),
      (special) => '\\${special[0]}',
    ),
    // An address leaves its scheme's own port out.
    if (read.port != _standardPort(read.scheme)) ':${read.port}',
    '/',
  ].join();
}

/// Whether [address] is a document that a page wrote into a frame of its own.
/// Any other `about:` address is an empty page, which would take the place of
/// what the frame shows. `about:blank` is one as well: a frame begins empty, so
/// one that isn't let go there is the same.
bool isOwnFrameDocument(Uri address) =>
    '${address.removeFragment()}' == 'about:srcdoc';

/// Whether an MCP app that declared [hosts] may go to [address], by the same
/// reading of them as [webViewHostRules]: for a web view that asks about each
/// request, or has no such rules.
bool declaredHostsAllow(Iterable<String> hosts, Uri address) {
  if (address.userInfo.isNotEmpty) return false;
  final host = address.host.contains(':') ? '[${address.host}]' : address.host;
  // Dart knows the standard port of http and https alone.
  final port = address.hasPort ? address.port : _standardPort(address.scheme);
  return hosts.map(_readDeclared).nonNulls.any(
    (read) =>
        read.scheme == address.scheme &&
        read.port == port &&
        (read.under ? host.endsWith('.${read.host}') : host == read.host),
  );
}

int _standardPort(String scheme) =>
    const {'https', 'wss'}.contains(scheme) ? 443 : 80;

/// A host as an app declares it; `under` for every host under it, not itself.
/// Null for one that is not written so.
({String scheme, bool under, String host, int port})? _readDeclared(
  String declared,
) {
  final match = _declaredHost.firstMatch(declared.trim().toLowerCase());
  if (match == null) return null;
  final [scheme!, wildcard, host!, port] = match.groups([1, 2, 3, 4]);
  return (
    scheme: scheme,
    under: wildcard != null,
    host: host,
    port: port == null ? _standardPort(scheme) : int.parse(port),
  );
}

final _declaredHost = RegExp(
  r'^(https?|wss?)://(\*\.)?([a-z0-9.-]+|\[[a-f0-9:]+\])(?::([0-9]{1,5}))?/?$',
);
