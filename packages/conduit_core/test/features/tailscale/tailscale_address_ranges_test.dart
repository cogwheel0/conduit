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
}
