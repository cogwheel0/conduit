// Writes every palette's colour roles, light and dark, to the Swift source
// of the ConduitTheme package (ios/ConduitTheme/Sources/ConduitTheme/
// Generated.swift), for native iPhone screens.
//
// Run from anywhere inside the repository:
//
//   dart run packages/conduit_theme/bin/export_theme_swift.dart
//
// `--check` exits 1 instead of writing when the file is stale. The package
// test `theme_swift_test.dart` fails the same way, so CI catches a palette
// edit that forgot to regenerate.

import 'package:conduit_theme/src/theme_swift.dart';

import 'src/generated_file.dart';

void main(List<String> args) => exportGeneratedFile(
  args,
  path: kSwiftThemePath,
  content: swiftThemeSource(),
  script: 'packages/conduit_theme/bin/export_theme_swift.dart',
);
