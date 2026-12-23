/// The wire contract's fingerprint: the host must have the same one, exactly
/// (`kConduitProtocolVersion` in `packages/conduit_protocol`). The sum of the
/// wire entries, as Dart adds up its own.
public let protocolVersion = wireVersion(of: wireEntries)

/// `wire-` and the low 48 bits of the sum of `entries` as twelve hex digits.
func wireVersion(of entries: [UInt64]) -> String {
  let sum = entries.reduce(0, &+) & 0xffff_ffff_ffff
  let hex = String(sum, radix: 16)
  return "wire-" + String(repeating: "0", count: 12 - hex.count) + hex
}
