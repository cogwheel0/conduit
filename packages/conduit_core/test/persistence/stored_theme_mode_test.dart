import 'package:checks/checks.dart';
import 'package:conduit_core/persistence/persistence_keys.dart';
import 'package:test/test.dart';

void main() {
  // The phone stores Flutter's enum text and the shared settings the bare
  // name, under one key: each host has to read what the other stored.
  test('a stored theme mode reads the same in either form', () {
    for (final (stored, mode) in <(String?, StoredThemeMode)>[
      ('ThemeMode.light', StoredThemeMode.light),
      ('light', StoredThemeMode.light),
      ('ThemeMode.dark', StoredThemeMode.dark),
      ('dark', StoredThemeMode.dark),
      ('ThemeMode.system', StoredThemeMode.system),
      ('system', StoredThemeMode.system),
      ('sepia', StoredThemeMode.system),
      ('', StoredThemeMode.system),
      (null, StoredThemeMode.system),
    ]) {
      check(because: '$stored', StoredThemeMode.parse(stored)).equals(mode);
    }
  });
}
