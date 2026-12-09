// Writes the computed desktop palettes to the JSON file the native desktop
// app embeds (desktop/crates/components/assets/themes/palettes.json).
//
// Run from anywhere inside the repository:
//
//   dart run packages/conduit_theme/bin/export_theme_json.dart
//
// `--check` exits 1 instead of writing when the file is stale. The package
// test `theme_json_test.dart` fails the same way, so CI catches a palette
// edit that forgot to regenerate.

import 'package:conduit_theme/src/theme_json.dart';

import 'src/generated_file.dart';

void main(List<String> args) => exportGeneratedFile(
  args,
  path: kDesktopThemeJsonPath,
  content: desktopThemeJson(),
  script: 'packages/conduit_theme/bin/export_theme_json.dart',
);
