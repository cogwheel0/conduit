import 'dart:io';

import 'package:conduit_theme/conduit_theme.dart';
import 'package:conduit_theme/src/theme_swift.dart';
import 'package:test/test.dart';

void main() {
  test('the committed Generated.swift is up to date', () {
    // `dart test` runs from the package directory.
    final committed = File('../../$kSwiftThemePath');
    expect(
      committed.existsSync(),
      isTrue,
      reason: '$kSwiftThemePath is missing',
    );
    expect(
      committed.readAsStringSync(),
      swiftThemeSource(),
      reason:
          'Generated.swift is stale: run '
          'dart run packages/conduit_theme/bin/export_theme_swift.dart',
    );
  });

  test('a palette is written as its id, its roles, its tokens and their '
      'exact ARGB', () {
    final swift = swiftThemeSource(
      palettes: [_palette('t3_chat', light: 0xFF102030, dark: 0x80A0B0C0)],
      defaultId: 't3_chat',
    );

    expect(
      swift,
      contains('''
public enum ConduitPaletteID: String, CaseIterable, Sendable {
  case t3Chat = "t3_chat"

  /// The palette used when a stored id is unknown or missing.
  public static let fallback: ConduitPaletteID = .t3Chat
}
'''),
    );
    expect(
      swift,
      contains('''
public enum ConduitColorRole: String, CaseIterable, Sendable {
  case background = "background"
  case foreground = "foreground"
'''),
    );
    expect(
      swift,
      contains('''
  public static let all: [ConduitPalette] = [
    ConduitPalette(
      id: .t3Chat,
      light: [
        .background: 0xFF102030,
        .foreground: 0xFF000000,
'''),
    );
    expect(
      swift,
      contains('''
      dark: [
        .background: 0x80A0B0C0,
        .foreground: 0xFF000000,
'''),
    );
    expect(
      swift,
      contains('''
public enum ConduitColorToken: String, CaseIterable, Sendable {
  case neutralTone00 = "neutralTone00"
'''),
    );
    // Tokens as computed from the roles, with an overlay's alpha kept.
    expect(
      swift,
      contains('''
      lightTokens: [
        .neutralTone00: 0xFF102030,
'''),
    );
    expect(swift, contains('        .overlayWeak: 0x14000000,\n'));
    expect(
      swift,
      contains('''
      darkTokens: [
        .neutralTone00: 0x80A0B0C0,
'''),
    );
    expect(swift, endsWith('      ]\n    ),\n  ]\n}\n'));
    expect(
      RegExp(
        r'^        \.\w+: 0x[0-9A-F]{8},$',
        multiLine: true,
      ).allMatches(swift).length,
      2 * 33 + 2 * kComputedColorTokens.length,
      reason: 'the 33 roles and the tokens in each mode',
    );
  });

  test('adding or removing a palette adds or removes only its own lines', () {
    final one = swiftThemeSource(
      palettes: [_palette('conduit')],
      defaultId: 'conduit',
    );
    final two = swiftThemeSource(
      palettes: [_palette('conduit'), _palette('night-owl')],
      defaultId: 'conduit',
    );

    expect(two, contains('  case nightOwl = "night-owl"\n'));
    expect(two, contains('      id: .nightOwl,\n'));
    expect(one, isNot(contains('nightOwl')));
    final added = two.split('\n').length - one.split('\n').length;
    // Its case, and its entry: the opening and id lines, 33 roles and two
    // brackets per mode, the tokens and two brackets per mode, and the
    // closing line.
    expect(
      added,
      1 + 2 + 2 * (33 + 2) + 2 * (kComputedColorTokens.length + 2) + 1,
    );
  });

  test('names become valid Swift identifiers', () {
    expect(swiftIdentifier('conduit'), 'conduit');
    expect(swiftIdentifier('t3_chat'), 't3Chat');
    expect(swiftIdentifier('Night-Owl 2'), 'nightOwl2');
    expect(swiftIdentifier('3d'), '_3d');
    expect(swiftIdentifier('default'), '`default`');
    expect(() => swiftIdentifier('__'), throwsArgumentError);
    expect(() => swiftIdentifier('all_cases'), throwsArgumentError);
    expect(() => swiftIdentifier('self'), throwsArgumentError);
  });

  test('an id is written as a Swift string literal', () {
    expect(swiftStringLiteral('t3_chat'), '"t3_chat"');
    expect(swiftStringLiteral(r'night"owl\'), r'"night\"owl\\"');
    expect(swiftStringLiteral('two\nlines\t'), r'"two\nlines\t"');

    final swift = swiftThemeSource(
      palettes: [_palette('night"owl')],
      defaultId: 'night"owl',
    );
    expect(swift, contains(r'case nightOwl = "night\"owl"'));
  });

  test('two ids that become one Swift name are refused', () {
    expect(
      () => swiftThemeSource(
        palettes: [_palette('t3_chat'), _palette('t3-chat')],
        defaultId: 't3_chat',
      ),
      throwsA(
        isA<ArgumentError>().having(
          (e) => e.message,
          'message',
          contains('t3Chat'),
        ),
      ),
    );
    expect(
      () => swiftThemeSource(
        palettes: [_palette('conduit')],
        defaultId: 'claude',
      ),
      throwsArgumentError,
    );
  });
}

ThemePalette _palette(
  String id, {
  int light = 0xFFFFFFFF,
  int dark = 0xFF000000,
}) => ThemePalette(
  id: id,
  labelKey: 'label',
  descriptionKey: 'description',
  light: _variant(light),
  dark: _variant(dark),
  preview: const <int>[],
);

/// [background] and black for every other role.
ThemeVariant _variant(int background) => ThemeVariant(
  background: background,
  foreground: 0xFF000000,
  card: 0xFF000000,
  cardForeground: 0xFF000000,
  popover: 0xFF000000,
  popoverForeground: 0xFF000000,
  primary: 0xFF000000,
  primaryForeground: 0xFF000000,
  secondary: 0xFF000000,
  secondaryForeground: 0xFF000000,
  muted: 0xFF000000,
  mutedForeground: 0xFF000000,
  accent: 0xFF000000,
  accentForeground: 0xFF000000,
  destructive: 0xFF000000,
  destructiveForeground: 0xFF000000,
  border: 0xFF000000,
  input: 0xFF000000,
  ring: 0xFF000000,
  sidebarBackground: 0xFF000000,
  sidebarForeground: 0xFF000000,
  sidebarPrimary: 0xFF000000,
  sidebarPrimaryForeground: 0xFF000000,
  sidebarAccent: 0xFF000000,
  sidebarAccentForeground: 0xFF000000,
  sidebarBorder: 0xFF000000,
  sidebarRing: 0xFF000000,
  success: 0xFF000000,
  successForeground: 0xFF000000,
  warning: 0xFF000000,
  warningForeground: 0xFF000000,
  info: 0xFF000000,
  infoForeground: 0xFF000000,
);
