import 'dart:math' as math;

/// The form a host takes in every routing comparison, so that two
/// spellings of one host are one key. It comes from the text alone, in
/// Dart, so it is the same on every OS and every machine (the platform's
/// own address parser looks a zone up among this machine's interfaces):
///
/// * percent-escapes, as `Uri` writes a host's non-ASCII bytes, decoded;
/// * brackets around an IPv6 literal dropped, and its zone (`%en0`, `%25en0`
///   in a URI) dropped: it names a link, not another address;
/// * lowercased, and a name's trailing dots dropped;
/// * an IP address in its canonical text: IPv6 compressed (RFC 5952), an
///   IPv4-mapped IPv6 address (`::ffff:100.64.1.5`) as its IPv4 address, and
///   IPv4 read as web views and the system resolver read it (`10.1`,
///   `0x7f.1` and `010.0.0.1` are `10.0.0.1`, `127.0.0.1` and `8.0.0.1`),
///   with at most one trailing dot (`10.1.` is `10.0.0.1`, `10.1..` a name);
/// * any other name label by label, a non-ASCII label as its punycode
///   A-label (`bücher` → `xn--bcher-kva`, RFC 3492). Nothing else of IDNA
///   is applied: no Unicode normalisation, no width or `ß` folding.
String tailscaleHostKey(String raw) {
  final host = _normalized(raw);
  final bytes = _addressOf(host);
  if (bytes != null) return tailscaleAddressText(bytes);
  return _withoutTrailingDots(host).split('.').map(_asciiLabel).join('.');
}

/// The address bytes (4 or 16) of the address [raw] names, read as
/// [tailscaleHostKey] reads it: an IPv4-mapped IPv6 address as its 4 IPv4
/// bytes. Null for a name. Decide whether a host is an address with this,
/// from the host: a name's key can read as one (`100.64.0.1..` keys as
/// `100.64.0.1`).
List<int>? tailscaleHostAddressBytes(String raw) {
  final bytes = _addressOf(_normalized(raw));
  if (bytes == null || bytes.length != 16) return bytes;
  final mapped =
      bytes.take(10).every((byte) => byte == 0) &&
      bytes[10] == 0xff &&
      bytes[11] == 0xff;
  return mapped ? bytes.sublist(12) : bytes;
}

/// [raw] decoded, unbracketed, without an IPv6 zone, and lowercased.
String _normalized(String raw) {
  var host = raw.trim();
  if (host.contains('%')) {
    try {
      host = Uri.decodeComponent(host);
    } on ArgumentError {
      // Not valid escapes: kept as written.
    } on FormatException {
      // Escapes that are not UTF-8: kept as written.
    }
  }
  if (host.startsWith('[') && host.endsWith(']')) {
    host = host.substring(1, host.length - 1);
  }
  final zone = host.indexOf('%');
  if (zone >= 0 && host.contains(':')) host = host.substring(0, zone);
  return host.toLowerCase();
}

// IPv4 is read with its own trailing dot, as the URL Standard reads it:
// `1.2.3.` is an address, `1.2.3..` a name.
List<int>? _addressOf(String host) => tailscaleAddressBytes(
  host.contains(':') ? _withoutTrailingDots(host) : host,
);

String _withoutTrailingDots(String host) {
  var name = host;
  while (name.endsWith('.')) {
    name = name.substring(0, name.length - 1);
  }
  return name;
}

/// [key]'s address bytes (4 or 16) when it is the key of an address, which
/// [tailscaleHostKey] writes in canonical form; null for a name's key, even
/// one a URL would read as an address (`10.1`, the key of the name `10.1..`).
/// Read keys with this, never with [tailscaleAddressBytes].
List<int>? tailscaleKeyAddressBytes(String key) {
  try {
    return key.contains(':')
        ? Uri.parseIPv6Address(key)
        : Uri.parseIPv4Address(key);
  } on FormatException {
    return null;
  }
}

/// [host]'s address bytes (4 or 16) when it is an IPv4 or IPv6 address,
/// parsed in Dart; null for a name.
List<int>? tailscaleAddressBytes(String host) {
  if (!host.contains(':')) return _ipv4Bytes(host);
  try {
    return Uri.parseIPv6Address(host);
  } on FormatException {
    return null;
  }
}

/// [host] as the URL Standard's IPv4 parser reads it: one to four parts
/// (a trailing dot allowed), each decimal, `0x` hex or `0`-led octal, the
/// last filling the bytes the others leave. Null for anything else, a
/// number no web view takes included.
List<int>? _ipv4Bytes(String host) {
  final parts = host.split('.');
  if (parts.length > 1 && parts.last.isEmpty) parts.removeLast();
  if (parts.length > 4) return null;
  final numbers = <int>[];
  for (final part in parts) {
    final number = _ipv4Number(part);
    if (number == null) return null;
    numbers.add(number);
  }
  final last = numbers.removeLast();
  if (numbers.any((number) => number > 255)) return null;
  if (last >= 1 << (8 * (4 - numbers.length))) return null;
  var address = last;
  for (var i = 0; i < numbers.length; i++) {
    address += numbers[i] << (8 * (3 - i));
  }
  return [
    for (var shift = 24; shift >= 0; shift -= 8) (address >> shift) & 0xff,
  ];
}

int? _ipv4Number(String part) {
  if (part.isEmpty) return null;
  var digits = part;
  var radix = 10;
  if (digits.startsWith('0x') || digits.startsWith('0X')) {
    digits = digits.substring(2);
    radix = 16;
  } else if (digits.length > 1 && digits.startsWith('0')) {
    digits = digits.substring(1);
    radix = 8;
  }
  if (digits.isEmpty) return 0;
  final valid = switch (radix) {
    16 => RegExp(r'^[0-9a-fA-F]+$'),
    8 => RegExp(r'^[0-7]+$'),
    _ => RegExp(r'^[0-9]+$'),
  };
  if (!valid.hasMatch(digits)) return null;
  // Leading zeros count for nothing; past 12 digits a number is larger
  // than any address, so it is refused before it can overflow.
  final significant = digits.replaceFirst(RegExp('^0+'), '');
  if (significant.length > 12) return null;
  return significant.isEmpty ? 0 : int.parse(significant, radix: radix);
}

/// [bytes] (4 or 16) as text: IPv4 dotted, an IPv4-mapped IPv6 address as
/// its IPv4 address (as `::ffff:` and its IPv4 address when [keepFamily],
/// for a range, whose prefix counts IPv6 bits), any other IPv6 address
/// compressed as RFC 5952 writes it (the longest run of zero groups, the
/// first of equal ones, as `::`).
String tailscaleAddressText(List<int> bytes, {bool keepFamily = false}) {
  if (bytes.length == 4) return bytes.join('.');
  final mapped =
      bytes.take(10).every((byte) => byte == 0) &&
      bytes[10] == 0xff &&
      bytes[11] == 0xff;
  if (mapped) {
    final ipv4 = bytes.sublist(12).join('.');
    return keepFamily ? '::ffff:$ipv4' : ipv4;
  }
  final groups = [
    for (var i = 0; i < 16; i += 2) (bytes[i] << 8) | bytes[i + 1],
  ];
  var bestStart = -1, bestLength = 0;
  for (var i = 0; i < 8;) {
    if (groups[i] != 0) {
      i++;
      continue;
    }
    var end = i;
    while (end < 8 && groups[end] == 0) {
      end++;
    }
    if (end - i > bestLength) {
      bestStart = i;
      bestLength = end - i;
    }
    i = end;
  }
  String hex(Iterable<int> part) =>
      part.map((group) => group.toRadixString(16)).join(':');
  if (bestLength < 2) return hex(groups);
  return '${hex(groups.take(bestStart))}::'
      '${hex(groups.skip(bestStart + bestLength))}';
}

String _asciiLabel(String label) {
  if (label.codeUnits.every((unit) => unit < 0x80)) return label;
  // No DNS label is longer, and encoding takes time by the square of it.
  if (label.runes.length > 63) return Uri.encodeComponent(label);
  return 'xn--${_punycode(label.runes.toList())}';
}

/// RFC 3492's encoding of [input], a label's code points.
String _punycode(List<int> input) {
  const base = 36, tMin = 1, tMax = 26, skew = 38, damp = 700;
  final output = StringBuffer();
  for (final point in input) {
    if (point < 0x80) output.writeCharCode(point);
  }
  final basic = output.length;
  var handled = basic;
  if (basic > 0) output.write('-');

  int digit(int value) => value < 26 ? value + 0x61 : value + 0x16;
  int adapt(int delta, int points, bool first) {
    delta = first ? delta ~/ damp : delta ~/ 2;
    delta += delta ~/ points;
    var k = 0;
    while (delta > ((base - tMin) * tMax) ~/ 2) {
      delta ~/= base - tMin;
      k += base;
    }
    return k + (base - tMin + 1) * delta ~/ (delta + skew);
  }

  var n = 0x80, delta = 0, bias = 72;
  while (handled < input.length) {
    final next = input.where((point) => point >= n).reduce(math.min);
    delta += (next - n) * (handled + 1);
    n = next;
    for (final point in input) {
      if (point < n) delta++;
      if (point != n) continue;
      var q = delta;
      for (var k = base; ; k += base) {
        final t = k <= bias ? tMin : (k >= bias + tMax ? tMax : k - bias);
        if (q < t) break;
        output.writeCharCode(digit(t + (q - t) % (base - t)));
        q = (q - t) ~/ (base - t);
      }
      output.writeCharCode(digit(q));
      bias = adapt(delta, handled + 1, handled == basic);
      delta = 0;
      handled++;
    }
    delta++;
    n++;
  }
  return output.toString();
}

/// [uri]'s origin as routing compares it: a web socket's is its server's.
String tailscaleOriginKey(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  final normalizedScheme = switch (scheme) {
    'ws' => 'http',
    'wss' => 'https',
    _ => scheme,
  };
  final host = tailscaleHostKey(uri.host);
  final port = uri.hasPort
      ? uri.port
      : (normalizedScheme == 'https' ? 443 : 80);
  return '$normalizedScheme://$host:$port';
}

/// [raw], a server's address as it was typed or saved, over https where it names
/// no scheme; null for none.
Uri? tailscaleServerUri(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  var uri = Uri.tryParse(trimmed);
  if (uri == null) return null;
  if (!uri.hasScheme) {
    uri = Uri.tryParse('https://$trimmed');
  }
  return uri;
}
