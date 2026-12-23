import XCTest

@testable import ConduitProtocol

final class ProtocolVersionTests: XCTestCase {
  /// The same sums as in Dart's `protocol_version_test.dart`.
  func testEntriesAddUpAsInDart() {
    XCTAssertEqual(wireVersion(of: []), "wire-000000000000")
    XCTAssertEqual(wireVersion(of: [0xffff_ffff_ffff, 0xabc]), "wire-000000000abb")
    XCTAssertEqual(wireVersion(of: [0x0123_4567_89ab, 1]), "wire-0123456789ac")
  }

  func testOneChangedEntryChangesTheVersion() {
    var entries = wireEntries
    XCTAssertEqual(wireVersion(of: entries), protocolVersion)
    entries[0] ^= 1
    XCTAssertNotEqual(wireVersion(of: entries), protocolVersion)
  }

  func testTheTableIsDarts() throws {
    let repo = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
      .deletingLastPathComponent().deletingLastPathComponent()
    let dart = try String(
      contentsOf: repo.appendingPathComponent(
        "packages/conduit_protocol/lib/src/generated/wire_entries.dart"), encoding: .utf8)
    let entries = dart.split(separator: "\n").compactMap { line -> UInt64? in
      guard let start = line.range(of: "': 0x") else { return nil }
      return UInt64(line[start.upperBound...].dropLast(), radix: 16)
    }
    XCTAssertEqual(wireEntries, entries)
  }
}
