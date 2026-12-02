// swift-tools-version:5.9

// The app's palettes for native screens: every palette's colour roles and
// the colour tokens the app computes from them, light and dark, which
// `packages/conduit_theme/bin/export_theme_swift.dart` writes into
// `Generated.swift` from the Dart palettes, and the few lines that turn a
// role or a token into a colour that follows the system's appearance.
//
// The iOS app links it in debug builds only (ios/Flutter/Release.xcconfig).
// It is checked with `swift test --package-path ios/ConduitTheme`.

import PackageDescription

let package = Package(
  name: "ConduitTheme",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [
    .library(name: "ConduitTheme", targets: ["ConduitTheme"]),
  ],
  targets: [
    .target(name: "ConduitTheme"),
    .testTarget(name: "ConduitThemeTests", dependencies: ["ConduitTheme"]),
  ]
)
