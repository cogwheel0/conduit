import 'package:checks/checks.dart';
import 'package:conduit/core/services/native_sheet_bridge.dart';
import 'package:conduit/features/settings/pages/core_settings_pages.dart';
import 'package:conduit_core/features/settings_pages/settings_pages.dart';
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the client is this platform, drawing every kind', () {
    for (final (platform, expected) in [
      (TargetPlatform.android, SettingsPlatform.android),
      (TargetPlatform.iOS, SettingsPlatform.ios),
    ]) {
      final client = settingsClientFor(platform);
      check(client.platform).equals(expected);
      check(client.kinds).deepEquals(SettingsRowKind.values.toSet());
    }
  });

  test('a page maps field for field, its sections kept as they are', () {
    const page = SettingsPage(
      id: 'page',
      title: 'Page',
      confirmId: 'save',
      confirmLabel: 'Save',
      busy: true,
      edited: true,
      discardPrompt: SettingsDiscardPrompt(
        title: 'Discard?',
        message: 'Lost',
        discardLabel: 'Discard',
        keepLabel: 'Keep',
      ),
      sections: [
        SettingsSection(
          title: 'Head',
          footer: 'Foot',
          reorderId: 'order',
          rows: [
            SettingsRow(
              id: 'row',
              title: 'Row',
              subtitle: 'Sub',
              symbol: 'bolt',
              kind: SettingsRowKind.dropdown,
              value: SettingsValue.text('b'),
              placeholder: 'Type',
              min: 1,
              max: 9,
              divisions: 8,
              keyboard: SettingsKeyboard.url,
              passwordRole: SettingsPasswordRole.newPassword,
              filterAllLabel: 'All',
              showsDisclosure: false,
              destructive: true,
              accent: true,
              checked: true,
              disabled: true,
              confirmMessage: 'Sure?',
              options: [
                SettingsOption(
                  id: 'b',
                  label: 'B',
                  subtitle: 'Bee',
                  symbol: 'b.circle',
                  enabled: false,
                  destructive: true,
                  filterGroup: 'g',
                  swatches: [1],
                  darkSwatches: [2],
                ),
              ],
            ),
            // Leads to another page, which a renderer opens by the row's id.
            SettingsRow(id: 'lead', title: 'Lead', opens: 'next-page'),
          ],
        ),
        SettingsSection(
          rows: [SettingsRow(id: 'tail', title: 'Tail')],
        ),
      ],
    );

    final detail = nativeSheetDetailOf(page);

    check(detail.id).equals('page');
    check(detail.title).equals('Page');
    check(detail.subtitle).isNull();
    check(detail.items).isEmpty();
    check(detail.confirmActionId).equals('save');
    check(detail.confirmActionLabel).equals('Save');
    check(detail.busy).isTrue();
    check(detail.edited).isTrue();
    check(detail.discardPrompt).isNotNull()
      ..has((p) => p.title, 'title').equals('Discard?')
      ..has((p) => p.message, 'message').equals('Lost')
      ..has((p) => p.discardLabel, 'discardLabel').equals('Discard')
      ..has((p) => p.keepLabel, 'keepLabel').equals('Keep');
    check(detail.sections).length.equals(2);
    final [first, second] = detail.sections;
    check(first.title).equals('Head');
    check(first.footer).equals('Foot');
    check(first.reorderActionId).equals('order');
    check(second.items.single.id).equals('tail');

    final row = first.items.first;
    check(row.id).equals('row');
    check(row.title).equals('Row');
    check(row.subtitle).equals('Sub');
    check(row.sfSymbol).equals('bolt');
    check(row.kind).equals(NativeSheetItemKind.dropdown);
    check(row.value).equals('b');
    check(row.placeholder).equals('Type');
    check(row.min).equals(1);
    check(row.max).equals(9);
    check(row.divisions).equals(8);
    check(row.keyboard).equals(NativeSheetKeyboard.url);
    check(row.passwordRole).equals(NativeSheetPasswordRole.newPassword);
    check(row.filterAllLabel).equals('All');
    check(row.showsDisclosure).equals(false);
    check(row.destructive).isTrue();
    check(row.accent).isTrue();
    check(row.checked).isTrue();
    check(row.disabled).isTrue();
    check(row.confirmMessage).equals('Sure?');
    final option = row.options.single;
    check(option.id).equals('b');
    check(option.label).equals('B');
    check(option.subtitle).equals('Bee');
    check(option.sfSymbol).equals('b.circle');
    check(option.enabled).isFalse();
    check(option.destructive).isTrue();
    check(option.filterGroup).equals('g');
    check(option.swatches).isNotNull().deepEquals([1]);
    check(option.darkSwatches).isNotNull().deepEquals([2]);

    check(first.items.last.id).equals('next-page');
  });

  test('every kind is drawn as the kind of the same name', () {
    for (final kind in SettingsRowKind.values) {
      final detail = nativeSheetDetailOf(
        SettingsPage(
          id: 'p',
          title: 'P',
          sections: [
            SettingsSection(
              rows: [SettingsRow(id: 'r', title: 'R', kind: kind)],
            ),
          ],
        ),
      );
      check(detail.sections.single.items.single.kind.name).equals(kind.name);
    }
  });

  test('a value goes out as the renderers hold it, and comes back as the '
      "row's kind takes it", () {
    for (final (value, held) in <(SettingsValue?, Object?)>[
      (null, null),
      (const SettingsValue.flag(true), true),
      (const SettingsValue.text('model:a'), 'model:a'),
      (const SettingsValue.number(2.5), 2.5),
      (const SettingsValue.order(['x', 'y']), ['x', 'y']),
    ]) {
      final out = nativeSheetValueOf(value);
      if (held is List) {
        check(out).isA<List<String>>().deepEquals(held);
      } else {
        check(out).equals(held);
      }
    }

    for (final (kind, sent, expected)
        in <(SettingsRowKind, Object?, SettingsValue?)>[
          (SettingsRowKind.toggle, true, const SettingsValue.flag(true)),
          (SettingsRowKind.toggle, 'true', null),
          (SettingsRowKind.slider, 3, const SettingsValue.number(3)),
          (SettingsRowKind.slider, 'x', null),
          (
            SettingsRowKind.textField,
            ' typed ',
            const SettingsValue.text(' typed '),
          ),
          (
            SettingsRowKind.multilineTextField,
            'a\nb',
            const SettingsValue.text('a\nb'),
          ),
          (SettingsRowKind.secureTextField, 's', const SettingsValue.text('s')),
          (SettingsRowKind.code, 'c', const SettingsValue.text('c')),
          // Option ids are the core's, passed back untouched.
          (
            SettingsRowKind.dropdown,
            'server-choice',
            const SettingsValue.text('server-choice'),
          ),
          (
            SettingsRowKind.dropdown,
            'model:m1',
            const SettingsValue.text('model:m1'),
          ),
          (
            SettingsRowKind.searchablePicker,
            'o',
            const SettingsValue.text('o'),
          ),
          (
            SettingsRowKind.segment,
            'newChat',
            const SettingsValue.text('newChat'),
          ),
          (
            SettingsRowKind.appearanceTiles,
            'dark',
            const SettingsValue.text('dark'),
          ),
          (
            SettingsRowKind.date,
            '2026-01-02T00:00:00.000',
            const SettingsValue.text('2026-01-02T00:00:00.000'),
          ),
          (
            SettingsRowKind.time,
            '2026-01-02T09:30:00.000',
            const SettingsValue.text('2026-01-02T09:30:00.000'),
          ),
          (SettingsRowKind.dropdown, true, null),
          // A tap.
          (SettingsRowKind.navigation, true, null),
          (SettingsRowKind.info, true, null),
          (SettingsRowKind.readOnlyText, true, null),
          (SettingsRowKind.diffLine, true, null),
        ]) {
      check(
        because: '$kind $sent',
        settingsValueFrom(kind, sent),
      ).equals(expected);
    }

    check(settingsOrderFrom(['b', 'a']))
        .equals(const SettingsValue.order(['b', 'a']));
    check(settingsOrderFrom(['b', 1])).isNull();
    check(settingsOrderFrom('b')).isNull();
  });

  group('a page as the renderer has drawn it', () {
    const page = SettingsPage(
      id: 'p',
      title: 'P',
      sections: [
        SettingsSection(
          reorderId: 'order',
          rows: [
            SettingsRow(
              id: 'a',
              title: 'A',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
            SettingsRow(
              id: 'b',
              title: 'B',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
            SettingsRow(
              id: 'c',
              title: 'C',
              kind: SettingsRowKind.toggle,
              value: SettingsValue.flag(true),
            ),
          ],
        ),
      ],
    );

    test('a switch flipped holds its new value', () {
      final drawn = settingsPageAsDrawn(
        page,
        'b',
        const SettingsValue.flag(false),
      );
      check(drawn.sections.single.rows[1].value)
          .equals(const SettingsValue.flag(false));
      check(drawn.sections.single.rows[0]).equals(page.sections.single.rows[0]);
    });

    test('rows dragged are in their new order, and equal the page the core '
        'answers with that order', () {
      final drawn = settingsPageAsDrawn(
        page,
        'order',
        const SettingsValue.order(['c', 'a', 'b']),
      );
      final rows = page.sections.single.rows;
      check(drawn).equals(
        page.copyWith(
          sections: [
            page.sections.single.copyWith(rows: [rows[2], rows[0], rows[1]]),
          ],
        ),
      );
    });

    test('a tap leaves it as it was', () {
      check(settingsPageAsDrawn(page, 'a', null)).equals(page);
    });
  });
}
