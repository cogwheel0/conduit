import 'package:conduit_core/features/tailscale/services/tailscale_address_ranges.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';

/// The characters Chromium keeps in a name as they are (`kHostCharLookup` in
/// url/url_canon_host.cc), less `,` and `;`: it copies a rule list as text
/// and splits it there (`ProxyHostMatchingRules::operator=`), so `*,.ts.net`
/// would become a rule for every host. A name with one of those just before
/// the part looked at stays unnamed.
const _nameCharacters =
    'abcdefghijklmnopqrstuvwxyz0123456789-._!"\$&\'()+=`{}~';

/// [wildcard] (such as `*.ts.net`) without [hosts], as Chromium host patterns
/// that together name every other host it names, those under a left-out host
/// too: Chromium's rules have no exceptions, but take a `*` anywhere. A host
/// costs about 54 patterns for each character before the wildcard's suffix.
/// Hosts the wildcard does not name change nothing.
List<String> wildcardWithout(String wildcard, Iterable<String> hosts) {
  assert(wildcard.startsWith('*.'));
  final suffix = wildcard.substring(1);
  final left = {
    for (final host in hosts)
      if (host.endsWith(suffix) && host != suffix) host,
  };
  return left.isEmpty ? [wildcard] : [..._longerThan(suffix, left)];
}

/// Whether [rules], as Chromium reads a web view's bypass rules, name [host],
/// a host's key or its text in a URL: a `*` stands for any characters or none,
/// a `?` for one or none (base/strings/pattern.h), a rule that starts with a
/// dot is read with a `*` before it (scheme_host_port_matcher_rule.cc), and
/// one with a `/` is a range of addresses.
bool chromiumRulesName(Iterable<String> rules, String host) {
  final address = tailscaleKeyAddressBytes(host);
  final name = host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
  return rules.any(
    (rule) => rule.contains('/')
        ? address != null && addressRangeHolds(rule, address)
        : _patternNames(rule.startsWith('.') ? '*$rule' : rule, name),
  );
}

bool _patternNames(String pattern, String name) {
  final rest = pattern.startsWith('*') ? pattern.substring(1) : pattern;
  if (!rest.contains(RegExp('[*?]'))) {
    return pattern.length == rest.length ? name == rest : name.endsWith(rest);
  }
  final expression = RegExp.escape(pattern)
      .replaceAll(r'\*', '.*')
      .replaceAll(r'\?', '.?');
  return RegExp('^$expression\$').hasMatch(name);
}

/// Patterns for every name that ends in [suffix] and is longer, less [left].
Iterable<String> _longerThan(String suffix, Set<String> left) sync* {
  // An escaped character (`%2A`): its capitals match no pattern, as rules
  // are lowercased, but a `?` stands for any character or none.
  yield '*%??$suffix';
  for (final character in _nameCharacters.split('')) {
    final longer = '$character$suffix';
    final inside = {
      for (final host in left)
        if (host.endsWith(longer)) host,
    };
    if (inside.isEmpty) {
      yield '*$longer';
      continue;
    }
    // No name starts with a dot, and as a rule that would name all under it.
    if (character != '.' && !inside.contains(longer)) yield longer;
    yield* _longerThan(longer, inside);
  }
}
