import 'dart:math';

import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_host_key.dart';
import 'package:test/test.dart';

void main() {
  // The key comes from the text alone: the same on every machine, whatever
  // its network interfaces, and on every OS.
  const keys = <String, String>{
    'fd7a:115c:a1e0:0:0:0:0:20': 'fd7a:115c:a1e0::20',
    '[FD7A:115C:A1E0::20]': 'fd7a:115c:a1e0::20',
    '2001:0db8:0000:0000:0001:0000:0000:0001': '2001:db8::1:0:0:1',
    '2001:db8:0:1:1:1:1:1': '2001:db8:0:1:1:1:1:1',
    '0:0:0:0:0:0:0:1': '::1',
    '::': '::',
    '::ffff:100.64.1.5': '100.64.1.5',
    '::FFFF:6440:105': '100.64.1.5',
    'fe80::1%25en0': 'fe80::1',
    'fe80::1%en0': 'fe80::1',
    '[fe80::1%25zz-not-an-interface]': 'fe80::1',
    '100.64.1.5': '100.64.1.5',
    'AI.Internal.LAN.': 'ai.internal.lan',
    'b%C3%BCcher.example': 'xn--bcher-kva.example',
    'münchen.de': 'xn--mnchen-3ya.de',
    'xn--bcher-kva.example': 'xn--bcher-kva.example',
    // IPv4 as web views and the system resolver read it (the URL
    // Standard): one to four parts, decimal, `0x` hex or `0`-led octal, the
    // last filling the bytes left.
    '1.2.3': '1.2.0.3',
    '10.1': '10.0.0.1',
    '10.1.': '10.0.0.1',
    // Only one trailing dot is dropped before IPv4 is read: with two, it is
    // a name, whose trailing dots go as any name's do.
    '10.1..': '10.1',
    '1.2.3..': '1.2.3',
    '0x7f.1': '127.0.0.1',
    '0X64.0x40.0.1': '100.64.0.1',
    '010.0.0.1': '8.0.0.1',
    '100.064.1.5': '100.52.1.5',
    '1681916161': '100.64.1.1',
    '0x': '0.0.0.0',
    '0x00000000000000000001': '0.0.0.1',
    // Not an address a browser takes: kept as a name.
    '1.2.3.4.5': '1.2.3.4.5',
    '256.1.1.1': '256.1.1.1',
    '1.2.65536': '1.2.65536',
    '4294967296': '4294967296',
    '09.1.1.1': '09.1.1.1',
    '0x1g.1': '0x1g.1',
    '1.2.3.example': '1.2.3.example',
    'a%FF.example': 'a%ff.example',
  };
  for (final MapEntry(key: written, value: key) in keys.entries) {
    test('$written is $key', () {
      check(tailscaleHostKey(written)).equals(key);
    });
  }

  // Every routing decision asks for a key: no host, however malformed,
  // makes it throw.
  test('any text has a key', () {
    final random = Random(1860);
    const pieces = ['%', '%FF', '%C3', '%25', '[', ']', ':', '::', '.', 'a'];
    for (var i = 0; i < 5000; i++) {
      final text = StringBuffer();
      for (var j = random.nextInt(12); j > 0; j--) {
        text.write(
          random.nextBool()
              ? pieces[random.nextInt(pieces.length)]
              : String.fromCharCode(random.nextInt(0x3000)),
        );
      }
      check(
        because: '$text',
        () => tailscaleHostKey('$text'),
      ).returnsNormally();
    }
  });
}
