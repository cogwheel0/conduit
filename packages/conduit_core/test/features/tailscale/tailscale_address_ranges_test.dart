import 'package:checks/checks.dart';
import 'package:conduit_core/features/tailscale/services/tailscale_address_ranges.dart';
import 'package:test/test.dart';

void main() {
  test('a range keeps its family as written, an IPv4-mapped one included', () {
    check(addressRangesWithout(['::ffff:192.0.2.0/120'], []))
        .deepEquals(['::ffff:192.0.2.0/120']);
    check(addressRangesWithout(['100.64.0.0/10'], []))
        .deepEquals(['100.64.0.0/10']);
    check(addressRangesWithout(['fd7a:115c:a1e0::/48'], []))
        .deepEquals(['fd7a:115c:a1e0::/48']);
  });

  // A host's key is an address only as the key writes one: `100.64.1` is
  // the key of the name `100.64.1..`, not of `100.64.0.1`.
  test('only an address cuts a range, never a name whose key looks short', () {
    check(addressRangesWithout(['100.64.0.0/10'], ['100.64.1']))
        .deepEquals(['100.64.0.0/10']);
    check(addressRangesWithout(['100.64.0.0/10'], ['100.64.0.1']))
        .not((it) => it.contains('100.64.0.0/10'));
  });
}
