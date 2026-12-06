// swift-tools-version:5.9

// The app's native iPhone screens: each one's model, which talks to the
// in-app host through a small client protocol `HostConnection` meets, and
// its SwiftUI view. The models use no UIKit, so `swift test --package-path
// ios/ConduitScreens` runs them on a Mac against a fake host; the views are
// iOS only.
//
// The iOS app links it in builds with native screens only
// (ios/Flutter/Release.xcconfig). It has no resources, so linking it copies
// nothing into the app.

import PackageDescription

let package = Package(
  name: "ConduitScreens",
  platforms: [.iOS(.v16), .macOS(.v13)],
  products: [
    .library(name: "ConduitScreens", targets: ["ConduitScreens"]),
  ],
  dependencies: [
    .package(path: "../ConduitProtocol"),
    .package(path: "../ConduitStrings"),
    .package(path: "../ConduitTheme"),
  ],
  targets: [
    .target(
      name: "ConduitScreens",
      dependencies: [
        .product(name: "ConduitProtocol", package: "ConduitProtocol"),
        .product(name: "ConduitStrings", package: "ConduitStrings"),
        .product(name: "ConduitTheme", package: "ConduitTheme"),
      ]
    ),
    .testTarget(name: "ConduitScreensTests", dependencies: ["ConduitScreens"]),
  ]
)
