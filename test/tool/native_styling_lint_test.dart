import 'package:flutter_test/flutter_test.dart';

import '../../tool/native_styling_lint.dart';

void main() {
  const cases = <(String, List<String>)>[
    // Colours written as numbers.
    (
      'v.backgroundColor = UIColor(white: 0.1, alpha: 0.75)',
      ['UIColor(white: 0.1, alpha: 0.75)'],
    ),
    (
      'let c = UIColor(red: 1, green: 0.5, blue: CGFloat(0), alpha: 1)',
      ['UIColor(red: 1, green: 0.5, blue: CGFloat(0), alpha: 1)'],
    ),
    (
      'Text("a").foregroundColor(Color(red: 0.2, green: 0.2, blue: 0.2))',
      ['Color(red: 0.2, green: 0.2, blue: 0.2)'],
    ),
    (
      'layer.fillColor = CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)',
      ['CGColor(srgbRed: 1, green: 0, blue: 0, alpha: 1)'],
    ),
    (
      'let c = #colorLiteral(red: 1, green: 0, blue: 0, alpha: 1)',
      ['#colorLiteral(red: 1, green: 0, blue: 0, alpha: 1)'],
    ),
    (
      'eyes.fillColor = Self.color(0xe8dcc3, alpha: 1)',
      ['color(0xe8dcc3, alpha: 1)'],
    ),
    (
      'shade = Self.color(0, alpha: 0x99 / 255)',
      ['color(0, alpha: 0x99 / 255)'],
    ),
    ('let c = UIColor(hex: "#ff8800")', ['UIColor(hex: "#ff8800")']),
    (
      'v.backgroundColor = .init(red: 1, green: 0, blue: 0, alpha: 1)',
      ['init(red: 1, green: 0, blue: 0, alpha: 1)'],
    ),
    // Colours that arrive as data, or arithmetic on palette colours.
    (
      'static func color(_ argb: UInt32) -> UIColor {\n  UIColor(\n    red: CGFloat((argb >> 16) & 0xFF) / 255, green: CGFloat((argb >> 8) & 0xFF) / 255,\n    blue: CGFloat(argb & 0xFF) / 255, alpha: 1)\n}',
      [],
    ),
    (
      'return UIColor(red: a.r + (b.r - a.r) * t, green: a.g, blue: a.b, alpha: 0.5)',
      [],
    ),
    ('body.fillColor = Self.color(face.color, alpha: 1)', []),
    ('let p = palette.uiColor(.background).withAlphaComponent(0.4)', []),
    ('label.textColor = .secondaryLabel; tint = UIColor.systemRed', []),
    ('let faceColor: UInt32 = 0x8b5cf6', []),
    // Fonts from a written size, or unscaled.
    (
      'label.font = .systemFont(ofSize: 17, weight: .semibold)',
      ['systemFont(ofSize: 17, weight: .semibold)'],
    ),
    ('Text("a").font(.system(size: 13))', ['system(size: 13)']),
    (
      'let f = UIFont(name: "Menlo", size: metric)',
      ['UIFont(name: "Menlo", size: metric)'],
    ),
    (
      't.font = UIFontMetrics(forTextStyle: .headline).scaledFont(\n  for: .systemFont(ofSize: 17, weight: .semibold))',
      ['systemFont(ofSize: 17, weight: .semibold)'],
    ),
    (
      'let f = UIFont.systemFont(ofSize: Metrics.icon)',
      ['systemFont(ofSize: Metrics.icon)'],
    ),
    (
      'title.font = Self.font(15, .regular, .subheadline)',
      ['font(15, .regular, .subheadline)'],
    ),
    (
      'let f = UIFont(descriptor: descriptor, size: 17)',
      ['UIFont(descriptor: descriptor, size: 17)'],
    ),
    (
      'Text("a").font(.custom("Menlo", fixedSize: 17))',
      ['custom("Menlo", fixedSize: 17)'],
    ),
    // Fonts from a text style.
    ('label.font = .preferredFont(forTextStyle: .body)', []),
    (
      'UIFontMetrics(forTextStyle: style).scaledFont(for: .systemFont(ofSize: size, weight: weight))',
      [],
    ),
    ('title.font = Self.font(Metrics.titleSize, .bold, .subheadline)', []),
    (
      'code = .monospacedSystemFont(ofSize: body.pointSize * 0.88, weight: .regular)',
      [],
    ),
    ('Text("a").font(.system(.body)); x.font(.headline)', []),
    ('UIFont(descriptor: d, size: 0)', []),
    // Comments, strings and the Mac's branch say nothing.
    ('// label.font = .systemFont(ofSize: 17)\n/* UIColor(white: 0) */', []),
    ('let s = "UIColor(white: 0.5, alpha: 1) \\(name)"', []),
    (
      'let s = #"a "systemFont(ofSize: 17)" b"#\nlet t = ##"""\n UIColor(white: 0) """ x\n"""##',
      [],
    ),
    (r'let s = #"text \#"# UIColor(white: 0.5, alpha: 1) text"#', []),
    (
      r'let s = "\(String("("))"; let f = UIFont.systemFont(ofSize: 15)',
      ['systemFont(ofSize: 15)'],
    ),
    ('UIFont.init(name: "Menlo", size: 17)', ['init(name: "Menlo", size: 17)']),
    (
      'UIFont.preferredFont(forTextStyle: .body).withSize(17)',
      ['withSize(17)'],
    ),
    (
      'let fixed: CGFloat = 17; let f = body.withSize(fixed)',
      ['withSize(fixed)'],
    ),
    ('let f = mono.withSize(body.pointSize)', []),
    ('let box = withSize(width)', []),
    (
      'extension UIFont { var fixed: UIFont { return withSize(17) } }',
      ['withSize(17)'],
    ),
    ('let f = metrics.scaledFont(for: mono.withSize(base))', []),
    (
      'typealias Ink = UIColor; let c = Ink.init(white: 0.5, alpha: 1)',
      ['init(white: 0.5, alpha: 1)'],
    ),
    (
      'let s = #"a"#; let f = UIFont.systemFont(ofSize: 15)',
      ['systemFont(ofSize: 15)'],
    ),
    (
      '#if canImport(UIKit)\n  let f = UIFont.preferredFont(forTextStyle: .body)\n#else\n  let f = NSFont.boldSystemFont(ofSize: 15)\n#endif',
      [],
    ),
    (
      '#if canImport(UIKit) // platform\n  let f = UIFont.preferredFont(forTextStyle: .body)\n#else /* Mac */\n  let f = NSFont.systemFont(ofSize: 15)\n#endif',
      [],
    ),
    (
      '#if canImport(UIKit)\n  let f = UIFont.systemFont(ofSize: 15)\n#endif',
      ['systemFont(ofSize: 15)'],
    ),
  ];

  for (final (source, expected) in cases) {
    test(source, () => expect(rawStyling(source), expected));
  }

  const list = '''
version: 1
exceptions:
  - path: a.swift
    match: 'systemFont(ofSize: 17)'
    count: 1
''';

  test('the list must match today exactly', () {
    expect(
      checkAllowlist({'a.swift|systemFont(ofSize: 17)': 1}, list),
      isEmpty,
    );
    expect(checkAllowlist({}, list), [contains('Stale entry')]);
    expect(checkAllowlist({'a.swift|systemFont(ofSize: 17)': 2}, list), [
      contains('Raw styling'),
    ]);
    expect(checkAllowlist({'b.swift|UIColor(white: 0)': 1}, list), [
      contains('Stale entry'),
      contains('Raw styling'),
    ]);
  });

  test('the list only shrinks', () {
    expect(checkAllowlistGrowth(list, 'version: 1\nexceptions: []\n'), isEmpty);
    expect(
      checkAllowlistGrowth(list, list.replaceFirst('count: 1', 'count: 2')),
      [contains('only shrinks')],
    );
    expect(checkAllowlistGrowth('version: 1\nexceptions: []\n', list), [
      contains('only shrinks'),
    ]);
  });
}
