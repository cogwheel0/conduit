// swift-tools-version:5.9

// The protocol's types for Swift: the DTOs, enums, error codes and method and
// event tables `packages/conduit_protocol/tool/generate_swift.dart` writes
// into `Generated.swift`, a JSON-RPC client over a transport the host
// supplies, and `HostConnection`, the client of the phone app's in-app host.
//
// The iOS app links it in debug builds only (ios/Flutter/Release.xcconfig).
// `swift test --package-path ios/ConduitProtocol` checks the types against
// the protocol's goldens in `packages/conduit_protocol/goldens`, and the
// connection against a fake host.

import PackageDescription

let package = Package(
  name: "ConduitProtocol",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [
    .library(name: "ConduitProtocol", targets: ["ConduitProtocol"]),
  ],
  targets: [
    .target(name: "ConduitProtocol"),
    .testTarget(name: "ConduitProtocolTests", dependencies: ["ConduitProtocol"]),
  ]
)
