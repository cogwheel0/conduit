import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/hermes_conversation_settings.dart';
import 'package:conduit/features/settings/pages/hermes_settings_pages.dart';
import 'package:conduit/l10n/app_localizations_en.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final l10n = AppLocalizationsEn();

  test('Group by Project can be switched on a Desktop Gateway alone, and says so '
      'elsewhere', () {
    for (final (on, kind, subtitle) in [
      (false, NativeSheetItemKind.toggle, null),
      (true, NativeSheetItemKind.toggle, null),
      (null, NativeSheetItemKind.info, l10n.hermesGroupByProjectNeedsGateway),
    ]) {
      final row = hermesConversationSections(
        l10n,
        showScheduledRuns: true,
        groupByProject: on,
      ).expand((section) => section.items).singleWhere(
        (item) => item.id == hermesSettingsRowId('group-by-project'),
      );
      check(because: '$on', row.kind).equals(kind);
      check(because: '$on', row.value).equals(on);
      check(because: '$on', row.subtitle).equals(subtitle);
    }
  });
}
