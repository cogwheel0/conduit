import 'package:checks/checks.dart';
import 'package:conduit/l10n/app_localizations.dart';
import 'package:flutter_test/flutter_test.dart';

/// Flutter's gen-l10n prints the ICU shorthand `#` as it is, so every plural
/// branch has to name its placeholder.
void main() {
  test('function, tool and model counts show the number in every language', () {
    for (final locale in AppLocalizations.supportedLocales) {
      final l10n = lookupAppLocalizations(locale);
      for (final count in [2, 5, 21]) {
        for (final text in [
          l10n.workspaceToolFunctionCount(count),
          l10n.hermesToolCount(count),
          l10n.directConnectionProbeConnectedModels(count),
        ]) {
          check(because: 'lib/l10n/app_$locale.arb', text).contains('$count');
        }
      }
    }
  });
}
