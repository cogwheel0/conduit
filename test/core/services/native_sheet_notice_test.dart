import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:flutter_test/flutter_test.dart';

const _why = "Your server didn't accept the change.";

NativeSheetItemConfig _says(String title) => NativeSheetItemConfig(
  id: title,
  title: title,
  kind: NativeSheetItemKind.info,
);

const _switch = NativeSheetItemConfig(
  id: 'switch',
  title: 'Memory',
  kind: NativeSheetItemKind.toggle,
  value: true,
);

/// Which row of a page is taken out of it, to be shown over it.
void main() {
  List<NativeSheetItemConfig> rowsOf(NativeSheetDetailConfig page) => [
    ...page.shownItems,
    for (final section in page.shownSections) ...section.items,
  ];

  for (final (what, announcement, sections, taken) in [
    (
      'above the rows',
      _why,
      [
        [_says(_why)],
        [_switch],
      ],
      true,
    ),
    (
      'first in the rows\' own group',
      _why,
      [
        [_says(_why), _switch],
      ],
      true,
    ),
    (
      'below another line',
      _why,
      [
        [_says('Ada')],
        [_says(_why)],
        [_switch],
      ],
      true,
    ),
    (
      'below a control, where it is said',
      _why,
      [
        [_switch],
        [_says(_why)],
      ],
      false,
    ),
    (
      'not announced, as the page has always had it',
      null,
      [
        [_says(_why)],
        [_switch],
      ],
      false,
    ),
    (
      'all there is on the page',
      _why,
      [
        [_says(_why)],
      ],
      false,
    ),
    (
      'announced, but on no row',
      _why,
      [
        [_says('Ada')],
        [_switch],
      ],
      false,
    ),
  ]) {
    test('$what: ${taken ? 'over the page' : 'where it is'}', () {
      for (final grouped in [true, false]) {
        final page = NativeSheetDetailConfig(
          id: 'page',
          title: 'Personalization',
          announcement: announcement,
          sections: [
            if (grouped)
              for (final items in sections)
                NativeSheetSectionConfig(items: items),
          ],
          items: [
            if (!grouped)
              for (final items in sections) ...items,
          ],
        );
        final all = [for (final items in sections) ...items];
        check(page.notice?.title).equals(taken ? _why : null);
        check(rowsOf(page)).deepEquals([
          for (final row in all)
            if (!taken || row.title != _why) row,
        ]);
        check(page.shownSections.where((section) => section.items.isEmpty))
            .isEmpty();
        // The iPhone's sheet is told the same.
        final map = page.toMap();
        check((map['notice'] as Map?)?['title']).equals(page.notice?.title);
      }
    });
  }
}
