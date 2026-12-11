import 'package:checks/checks.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../tool/screen_check.dart';

Map<String, Object?> rect(num x, num y, num w, num h) => {
  'x': x,
  'y': y,
  'w': w,
  'h': h,
};

/// A 393×852 iPhone screen in light, its safe area 59 above and 34 below.
Map<String, Object?> screen(
  List<Map<String, Object?>> nodes, {
  String platform = 'ios',
  String scheme = 'light',
  Map<String, Object?>? keyboard,
}) => {
  'platform': platform,
  'source': 'uikit',
  'screen': {'w': 393, 'h': 852},
  'safeArea': {'top': 59, 'left': 0, 'bottom': 34, 'right': 0},
  'keyboard': keyboard,
  'scheme': scheme,
  'nodes': nodes,
};

Map<String, Object?> button(
  String id, {
  Map<String, Object?>? frame,
  String? label = 'Send',
  String? parent,
  Map<String, Object?> extra = const {},
}) => {
  'id': id,
  'parent': parent,
  'kind': 'control',
  'frame': frame ?? rect(16, 200, 44, 44),
  'a11y': {'label': label, 'role': 'button', 'exposed': true},
  ...extra,
};

Map<String, Object?> text(
  String id,
  String words, {
  Map<String, Object?>? frame,
  String? parent,
  Map<String, Object?> extra = const {},
}) => {
  'id': id,
  'parent': parent,
  'kind': 'text',
  'frame': frame ?? rect(16, 100, 200, 22),
  'text': words,
  'fontSize': 17,
  'fontWeight': 400,
  'a11y': {'label': words, 'role': 'staticText', 'exposed': true},
  ...extra,
};

void main() {
  final cases =
      <({String name, Map<String, Object?> dump, List<String> rules})>[
        (
          name: 'a clean screen',
          dump: screen([text('t', 'Plums'), button('b')]),
          rules: [],
        ),
        (
          name: 'truncated text',
          dump: screen([
            text('t', 'A long invented title', extra: {'truncated': true}),
          ]),
          rules: ['text-truncated'],
        ),
        (
          name: 'text squeezed to no width',
          dump: screen([text('t', 'Plums', frame: rect(16, 100, 0, 22))]),
          rules: ['text-zero'],
        ),
        (
          name: 'text cut by a clipping ancestor',
          dump: screen([
            text(
              't',
              'Plums',
              extra: {
                'clip': rect(16, 100, 120, 22),
                'textRect': rect(16, 100, 160, 22),
              },
            ),
          ]),
          rules: ['text-clipped'],
        ),
        (
          name: 'a clip that holds the text whole',
          dump: screen([
            text('t', 'Plums', extra: {'clip': rect(0, 0, 393, 852)}),
          ]),
          rules: [],
        ),
        (
          name: 'a control under a bar in front of it',
          dump: screen([
            button('b', frame: rect(16, 60, 44, 44)),
            {'id': 'bar', 'kind': 'bar', 'frame': rect(0, 0, 393, 103)},
          ]),
          rules: ['under-bar'],
        ),
        (
          name: "a bar's own button is not under it",
          dump: screen([
            {'id': 'bar', 'kind': 'bar', 'frame': rect(0, 0, 393, 103)},
            button('b', frame: rect(16, 59, 44, 44), parent: 'bar'),
          ]),
          rules: [],
        ),
        (
          name: 'a row that scrolls under a bar',
          dump: screen([
            {'id': 's', 'kind': 'scroll', 'frame': rect(0, 0, 393, 852)},
            button('b', frame: rect(16, 60, 44, 44), parent: 's'),
            {'id': 'bar', 'kind': 'bar', 'frame': rect(0, 0, 393, 103)},
          ]),
          rules: [],
        ),
        (
          name: 'a control under the keyboard',
          dump: screen([
            button('b', frame: rect(16, 600, 44, 44)),
          ], keyboard: rect(0, 516, 393, 336)),
          rules: ['under-keyboard'],
        ),
        (
          name: 'a control in the home indicator area',
          dump: screen([button('b', frame: rect(16, 800, 44, 44))]),
          rules: ['outside-safe'],
        ),
        (
          name: 'a small target',
          dump: screen([button('b', frame: rect(16, 200, 30, 30))]),
          rules: ['small-target'],
        ),
        (
          name: 'a small drawn control with a full tap area',
          dump: screen([
            button(
              'b',
              frame: rect(16, 200, 30, 30),
              extra: {
                'hit': {'w': 44, 'h': 44},
              },
            ),
          ]),
          rules: [],
        ),
        (
          name: 'a 44 pt target on Android',
          dump: screen([button('b')], platform: 'android'),
          rules: ['small-target'],
        ),
        (
          name: 'a disabled small control',
          dump: screen([
            button(
              'b',
              frame: rect(16, 200, 30, 30),
              extra: {'enabled': false},
            ),
          ]),
          rules: [],
        ),
        (
          name: 'a 28 pt button on the Mac',
          dump: screen([
            button('b', frame: rect(16, 200, 28, 28)),
          ], platform: 'mac'),
          rules: [],
        ),
        (
          name: 'a card whose fill is its backdrop',
          dump: screen([
            {
              'id': 'card',
              'kind': 'container',
              'frame': rect(16, 120, 361, 80),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            text('t', 'Plums', parent: 'card'),
          ]),
          rules: ['card-invisible'],
        ),
        (
          name: 'a box wholly covered by a child shows none of its fill',
          dump: screen([
            {
              'id': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            {
              'id': 'picture',
              'parent': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'paints': true,
            },
          ]),
          rules: [],
        ),
        (
          name: 'a picture over half the box leaves the other half bare',
          dump: screen([
            {
              'id': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            {
              'id': 'picture',
              'parent': 'frame',
              'kind': 'container',
              'frame': rect(60, 161, 56, 56),
              'paints': true,
            },
          ]),
          rules: ['card-invisible'],
        ),
        (
          name: 'a picture covers all that a clip leaves of its box',
          dump: screen([
            {
              'id': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'clip': rect(32, 161, 28, 56),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            {
              'id': 'picture',
              'parent': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'clip': rect(32, 161, 28, 56),
              'paints': true,
            },
          ]),
          rules: [],
        ),
        (
          name: 'a clear wrapper over the whole box covers nothing',
          dump: screen([
            {
              'id': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            {
              'id': 'picture',
              'parent': 'frame',
              'kind': 'container',
              'frame': rect(32, 161, 56, 56),
            },
          ]),
          rules: ['card-invisible'],
        ),
        (
          name: 'a page as wide as the screen, filled as its window',
          dump: screen([
            {
              'id': 'page',
              'kind': 'container',
              'frame': rect(0, 0, 393, 852),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
            },
            text('t', 'Plums', parent: 'page'),
          ]),
          rules: [],
        ),
        (
          name: 'a card with an edge',
          dump: screen([
            {
              'id': 'card',
              'kind': 'container',
              'frame': rect(16, 120, 361, 80),
              'fill': '#FFFFFFFF',
              'backdrop': '#FFFFFFFF',
              'edge': true,
            },
            text('t', 'Plums', parent: 'card'),
          ]),
          rules: [],
        ),
        (
          name: 'a grouped card on its page',
          dump: screen([
            {
              'id': 'card',
              'kind': 'container',
              'frame': rect(16, 120, 361, 80),
              'fill': '#FFFFFFFF',
              'backdrop': '#F2F2F7FF',
            },
            text('t', 'Plums', parent: 'card'),
          ]),
          rules: [],
        ),
        (
          name: 'light grey body text',
          dump: screen([
            text('t', 'Plums', extra: {'fg': '#AAAAAAFF', 'bg': '#FFFFFFFF'}),
          ]),
          rules: ['contrast'],
        ),
        (
          name: 'the same grey at a large size',
          dump: screen([
            text(
              't',
              'Plums',
              extra: {'fg': '#949494FF', 'bg': '#FFFFFFFF', 'fontSize': 28},
            ),
          ]),
          rules: [],
        ),
        (
          name: 'the same grey bold at 20 pt',
          dump: screen([
            text(
              't',
              'Plums',
              extra: {
                'fg': '#949494FF',
                'bg': '#FFFFFFFF',
                'fontSize': 20,
                'fontWeight': 700,
              },
            ),
          ]),
          rules: [],
        ),
        (
          name: 'large text under 3:1',
          dump: screen([
            text(
              't',
              'Plums',
              extra: {'fg': '#CCCCCCFF', 'bg': '#FFFFFFFF', 'fontSize': 28},
            ),
          ]),
          rules: ['contrast'],
        ),
        (
          name: "the platform's secondary label",
          dump: screen([
            text(
              't',
              'Plums',
              extra: {
                'fg': '#3C3C4399',
                'bg': '#FFFFFFFF',
                'tone': 'secondary',
              },
            ),
          ]),
          rules: [],
        ),
        (
          name: 'a placeholder and a tertiary label',
          dump: screen([
            text(
              'p',
              'Message',
              extra: {
                'fg': '#C4C4C6FF',
                'bg': '#FFFFFFFF',
                'tone': 'placeholder',
              },
            ),
            text(
              't',
              'Plums',
              extra: {'fg': '#C4C4C6FF', 'bg': '#FFFFFFFF', 'tone': 'tertiary'},
            ),
          ]),
          rules: [],
        ),
        (
          name: "a disabled control's label",
          dump: screen([
            button('b', extra: {'enabled': false}),
            text(
              't',
              'Send',
              parent: 'b',
              frame: rect(20, 210, 36, 22),
              extra: {'fg': '#C4C4C6FF', 'bg': '#FFFFFFFF'},
            ),
          ]),
          rules: [],
        ),
        (
          name: 'translucent white text in dark',
          dump: screen([
            text('t', 'Plums', extra: {'fg': '#FFFFFF33', 'bg': '#00000000'}),
          ], scheme: 'dark'),
          rules: ['contrast'],
        ),
        (
          name: 'an icon button with no name',
          dump: screen([button('b', label: null)]),
          rules: ['unnamed'],
        ),
        (
          name: 'a control kept from the screen reader on purpose',
          dump: screen([
            {
              ...button('b', label: null),
              'a11y': {'exposed': false},
            },
          ]),
          rules: [],
        ),
        (
          name: 'a hidden control VoiceOver still reaches',
          dump: screen([
            button('b', extra: {'hidden': true}),
          ]),
          rules: ['hidden-reachable'],
        ),
        (
          name: 'a control in a hidden container, no longer exposed',
          dump: screen([
            {
              'id': 'c',
              'kind': 'container',
              'frame': rect(0, 0, 393, 852),
              'hidden': true,
            },
            {
              ...button('b', parent: 'c'),
              'a11y': {'label': 'Send', 'exposed': false},
            },
          ]),
          rules: [],
        ),
        (
          name: 'a control in a hidden container, still exposed',
          dump: screen([
            {
              'id': 'c',
              'kind': 'container',
              'frame': rect(0, 0, 393, 852),
              'hidden': true,
            },
            button('b', parent: 'c'),
          ]),
          rules: ['hidden-reachable'],
        ),
        (
          name:
              'a row scrolled below its list: cut text and an undrawn '
              'control are the scroll, not defects',
          dump: screen([
            {'id': 's', 'kind': 'scroll', 'frame': rect(0, 0, 393, 852)},
            text(
              't',
              'Pears',
              parent: 's',
              frame: rect(16, 860, 200, 22),
              extra: {'clip': rect(0, 0, 393, 852)},
            ),
            button(
              'b',
              parent: 's',
              frame: rect(16, 900, 361, 86),
              extra: {'hidden': true},
            ),
          ]),
          rules: [],
        ),
        (
          name:
              'an unnamed control on its named parent\'s frame is read with it',
          dump: screen([
            button('row', label: 'Quince', frame: rect(16, 200, 361, 86)),
            button(
              'inner',
              label: '',
              parent: 'row',
              frame: rect(16, 200, 361, 86),
            ),
          ]),
          rules: [],
        ),
        (
          name: 'a box clips its text at the screen\'s edge, in a tall list',
          dump: screen([
            {'id': 'list', 'kind': 'scroll', 'frame': rect(0, 59, 393, 841)},
            text(
              't',
              'Figs',
              parent: 'list',
              frame: rect(32, 840, 300, 22),
              extra: {'clip': rect(32, 840, 100, 22)},
            ),
          ]),
          rules: ['text-clipped'],
        ),
        (
          name: 'a tap area that only wraps a named control is that control',
          dump: screen([
            button('row', label: '', frame: rect(0, 386, 393, 50)),
            button('inner', parent: 'row', frame: rect(8, 387, 377, 48)),
          ]),
          rules: [],
        ),
        (
          name: 'a tap area around a named control VoiceOver cannot reach',
          dump: screen([
            button('row', label: '', frame: rect(0, 386, 393, 50)),
            {
              ...button('inner', parent: 'row', frame: rect(8, 387, 377, 48)),
              'a11y': {'label': 'Send', 'role': 'button', 'exposed': false},
            },
          ]),
          rules: ['unnamed'],
        ),
        (
          name: 'a tap area with a small named control in it has no name',
          dump: screen([
            button('row', label: '', frame: rect(0, 386, 393, 50)),
            button('inner', parent: 'row', frame: rect(8, 387, 44, 48)),
          ]),
          rules: ['unnamed'],
        ),
        (
          name:
              'a row Flutter\'s list shows only the top of is not a small '
              'target',
          dump: {
            ...screen([
              {'id': 'list', 'kind': 'scroll', 'frame': rect(0, 59, 393, 793)},
              button('cut', parent: 'list', frame: rect(0, 832, 393, 20)),
              button('short', parent: 'list', frame: rect(0, 400, 393, 20)),
              button('corner', parent: 'list', frame: rect(0, 500, 20, 20)),
              button('narrow', parent: 'list', frame: rect(8, 59, 20, 44)),
            ]),
            'source': 'flutter',
          },
          rules: ['small-target', 'small-target', 'small-target'],
        ),
        (
          name: 'UIKit gives a whole frame, so a short row at the edge is one',
          dump: screen([
            {'id': 'list', 'kind': 'scroll', 'frame': rect(0, 59, 393, 793)},
            button('cut', parent: 'list', frame: rect(0, 832, 393, 20)),
          ]),
          rules: ['small-target'],
        ),
        (
          name: 'a control over the whole screen is not outside the safe area',
          dump: screen([button('scrim', frame: rect(0, 0, 393, 852))]),
          rules: [],
        ),
        (
          name: 'a page slid off the screen is not judged',
          dump: screen([
            button('b', label: '', frame: rect(420, 200, 20, 20)),
            text('t', 'Figs', frame: rect(420, 100, 0, 22)),
          ]),
          rules: [],
        ),
        (
          name: 'text squeezed to nothing at the screen\'s own edge',
          dump: screen([text('t', 'Figs', frame: rect(0, 100, 0, 22))]),
          rules: ['text-zero'],
        ),
        (
          name:
              'a system bar places and hit-tests its own items; any other '
              'bar is judged',
          dump: screen([
            {
              'id': 'tabs',
              'kind': 'bar',
              'frame': rect(21, 791, 351, 62),
              'system': true,
            },
            button('a', parent: 'tabs', frame: rect(25, 795, 95, 54)),
            button('c', parent: 'tabs', frame: rect(300, 800, 32, 21)),
            {'id': 'own', 'kind': 'bar', 'frame': rect(0, 59, 393, 44)},
            button('d', parent: 'own', frame: rect(300, 70, 32, 21)),
          ]),
          rules: ['small-target'],
        ),
        (
          name:
              'the system\'s own switch keeps the size the system gives it, '
              'and its bar names its own back button',
          dump: screen([
            button('s', frame: rect(303, 410, 63, 28), extra: {'system': true}),
            {
              'id': 'nav',
              'kind': 'bar',
              'frame': rect(0, 59, 393, 54),
              'system': true,
            },
            button(
              'back',
              label: '',
              parent: 'nav',
              frame: rect(16, 64, 44, 44),
            ),
          ]),
          rules: [],
        ),
        (
          name:
              'a row below the screen in a list taller than it is scrolled '
              'out, not hidden or clipped',
          dump: screen([
            {'id': 'outer', 'kind': 'scroll', 'frame': rect(0, 59, 393, 793)},
            {
              'id': 'inner',
              'parent': 'outer',
              'kind': 'scroll',
              'frame': rect(16, 132, 361, 1220),
            },
            text(
              't',
              'Quinces',
              parent: 'inner',
              frame: rect(73, 840, 209, 34),
              extra: {'clip': rect(0, 59, 393, 793)},
            ),
            button(
              'b',
              parent: 'inner',
              frame: rect(303, 948, 63, 44),
              extra: {'hidden': true},
            ),
          ]),
          rules: [],
        ),
        (
          name: 'an unnamed icon button inside a named row is unnamed',
          dump: screen([
            button('row', label: 'Quince', frame: rect(16, 200, 361, 86)),
            button(
              'inner',
              label: '',
              parent: 'row',
              frame: rect(325, 221, 44, 44),
            ),
          ]),
          rules: ['unnamed'],
        ),
      ];

  for (final c in cases) {
    test(c.name, () {
      expect([for (final f in judgeScreen(c.dump)) f.rule], c.rules);
    });
  }

  test('a finding names the node and its frame, on one line', () {
    final found = judgeScreen(
      screen([button('b', label: 'Send\nnow', frame: rect(16, 200, 30, 30))]),
    );
    expect(
      found.single.toString(),
      'small-target   "Send now" [16,200 30×30]: 30×30 target, under the 44×44 minimum',
    );
  });

  test('only what shows counts as judged', () {
    int judged(List<Map<String, Object?>> nodes) =>
        inspectScreen(screen(nodes)).judged;
    check(judged([button('b')])).equals(1);
    check(
      judged([
        {'id': 'box', 'kind': 'container', 'hidden': true},
        text('t', 'Figs', parent: 'box'),
      ]),
    ).equals(0);
  });

  test('contrast ratio matches WCAG', () {
    expect(contrastRatio([0, 0, 0], [255, 255, 255]), closeTo(21, 0.01));
    expect(
      contrastRatio([118, 118, 118], [255, 255, 255]),
      closeTo(4.54, 0.01),
    );
  });
}
