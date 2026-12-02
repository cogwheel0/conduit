// swift-tools-version:5.9

// The app's strings for native iPhone screens, in every locale the app ships:
// `tool/generate_ios_strings.dart` writes them from `lib/l10n/app_*.arb` for
// the keys in `keys.txt`, as Swift tables and a typed accessor per key. The
// package has no resources, so linking it copies nothing into the app.
//
// The iOS app links it in debug builds only (ios/Flutter/Release.xcconfig).
// `swift test --package-path ios/ConduitStrings` checks the generated tables,
// on invented strings in `Tests/Fixtures`, and the plural rules against
// Foundation's own `.stringsdict` lookup.

import PackageDescription

let package = Package(
  name: "ConduitStrings",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [
    .library(name: "ConduitStrings", targets: ["ConduitStrings"]),
  ],
  targets: [
    .target(name: "ConduitStrings"),
    .testTarget(name: "ConduitStringsTests", dependencies: ["ConduitStrings"]),
  ]
)
