// swift-tools-version:5.9

// The app's strings for native iPhone screens, in every locale the app ships:
// `tool/generate_ios_strings.dart` writes them from `lib/l10n/app_*.arb` for
// the keys in `keys.txt`, as `.lproj` resources and a typed accessor per key.
//
// Nothing links this package yet. `swift test --package-path
// ios/ConduitStrings` checks the generated formats with Foundation's own
// lookup, on invented strings in `Tests/Fixtures`.

import PackageDescription

let package = Package(
  name: "ConduitStrings",
  defaultLocalization: "en",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [
    .library(name: "ConduitStrings", targets: ["ConduitStrings"]),
  ],
  targets: [
    .target(name: "ConduitStrings", resources: [.process("Resources")]),
    .testTarget(
      name: "ConduitStringsTests",
      dependencies: ["ConduitStrings"],
      resources: [.process("Resources")]
    ),
  ]
)
