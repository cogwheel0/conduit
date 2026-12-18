import 'dart:math' as math;

/// The form a host takes in every routing comparison, so that two
/// spellings of one host are one key. It comes from the text alone, in
/// Dart, so it is the same on every OS and every machine (the platform's
/// own address parser looks a zone up among this machine's interfaces):
///
/// * percent-escapes, as `Uri` writes a host's non-ASCII bytes, decoded;
/// * brackets around an IPv6 literal dropped, and its zone (`%en0`, `%25en0`
///   in a URI) dropped: it names a link, not another address;
/// * lowercased, and trailing dots dropped;
/// * an IP address in its canonical text: IPv6 compressed (RFC 5952), and
///   an IPv4-mapped IPv6 address (`::ffff:100.64.1.5`) as its IPv4 address;
/// * any other name label by label, a non-ASCII label as its punycode
///   A-label (`bücher` → `xn--bcher-kva`, RFC 3492). Nothing else of IDNA
///   is applied: no Unicode normalisation, no width or `ß` folding.
String tailscaleHostKey(String raw) {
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
  host = host.toLowerCase();
  while (host.endsWith('.')) {
    host = host.substring(0, host.length - 1);
  }
  final bytes = tailscaleAddressBytes(host);
  if (bytes != null) return tailscaleAddressText(bytes);
  return host.split('.').map(_asciiLabel).join('.');
}

/// [host]'s address bytes (4 or 16) when it is a plain IPv4 or IPv6
/// address, parsed in Dart; null for a name.
List<int>? tailscaleAddressBytes(String host) {
  try {
    return host.contains(':')
        ? Uri.parseIPv6Address(host)
        : Uri.parseIPv4Address(host);
  } on FormatException {
    return null;
  }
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
