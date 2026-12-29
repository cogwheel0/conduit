import 'package:conduit/features/settings/pages/direct_connection_page_ids.dart';
import 'package:conduit/features/settings/pages/direct_connection_settings_page_builders.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:conduit_core/providers/held_for_account.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:riverpod/riverpod.dart';

void main() {
  test('the server connections of an account just switched to are loading, '
      'not failed', () {
    final page = buildDirectConnectionsPage(
      AppLocalizationsEn(),
      DirectSettingsView(
        profiles: const AsyncData([]),
        openWebUi: emptyForAccount(),
        showOpenWebUi: true,
      ),
    );

    final ids = [
      for (final section in page.sections)
        for (final row in section.items) row.id,
    ];
    expect(ids, contains(endsWith('-openwebui-loading')));
    expect(ids, isNot(contains(directRowId('retry-openwebui'))));
  });
}
