import 'dart:io';
import 'dart:typed_data';

/// [ranges] (CIDR blocks such as `100.64.0.0/10`) with each address in
/// [hosts] that falls inside one cut out, as the fewest blocks that still
/// cover the rest: an address costs one block per bit below its range's
/// prefix (22 in `100.64.0.0/10`, 80 in a `/48`). Hosts that are names, or
/// outside every range, change nothing.
List<String> addressRangesWithout(List<String> ranges, Iterable<String> hosts) {
  final addresses = [for (final host in hosts) ?InternetAddress.tryParse(host)];
  return [for (final range in ranges) ..._rangeWithout(range, addresses)];
}

Iterable<String> _rangeWithout(
  String range,
  List<InternetAddress> addresses,
) sync* {
  final [base, prefix] = range.split('/');
  final block = InternetAddress(base);
  final bits = block.rawAddress.length * 8;
  final cut = [
    for (final address in addresses)
      if (address.type == block.type) _valueOf(address.rawAddress),
  ];
  yield* _split(_valueOf(block.rawAddress), int.parse(prefix), bits, cut);
}

Iterable<String> _split(
  BigInt base,
  int prefix,
  int bits,
  List<BigInt> cut,
) sync* {
  final shift = bits - prefix;
  final inside = [
    for (final address in cut)
      if (address >> shift == base >> shift) address,
  ];
  if (inside.isEmpty) {
    yield '${_format(base, bits)}/$prefix';
    return;
  }
  // The address itself: left out.
  if (prefix == bits) return;
  final half = BigInt.one << (shift - 1);
  yield* _split(base, prefix + 1, bits, inside);
  yield* _split(base + half, prefix + 1, bits, inside);
}

BigInt _valueOf(List<int> bytes) =>
    bytes.fold(BigInt.zero, (value, byte) => (value << 8) | BigInt.from(byte));

String _format(BigInt value, int bits) {
  final bytes = Uint8List(bits ~/ 8);
  var rest = value;
  for (var i = bytes.length - 1; i >= 0; i--) {
    bytes[i] = (rest & BigInt.from(0xff)).toInt();
    rest >>= 8;
  }
  return InternetAddress.fromRawAddress(bytes).address;
}
