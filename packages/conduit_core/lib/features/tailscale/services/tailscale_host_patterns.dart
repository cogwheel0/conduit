/// What a name on a tailnet is written with.
const _nameCharacters = 'abcdefghijklmnopqrstuvwxyz0123456789-._';

/// [wildcard] (such as `*.ts.net`) without [hosts], as Chromium host patterns
/// that together name every other host it names, those under a left-out host
/// too: Chromium's rules have no exceptions, but take a `*` anywhere. A host
/// costs about 38 patterns for each character before the wildcard's suffix.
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

/// Patterns for every name that ends in [suffix] and is longer, less [left].
Iterable<String> _longerThan(String suffix, Set<String> left) sync* {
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
