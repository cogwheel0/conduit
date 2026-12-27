import 'dart:math' as math;

import 'package:conduit_theme/conduit_theme.dart';
import 'package:test/test.dart';

void main() {
  test('every palette computes the expected tokens in both modes', () {
    expect(
      kConduitPalettes.map((p) => p.id),
      _expected.keys,
      reason: 'a palette was added or removed: add its row to the table',
    );
    for (final palette in kConduitPalettes) {
      for (final (mode, variant) in <(String, ThemeVariant)>[
        ('light', palette.light),
        ('dark', palette.dark),
      ]) {
        final tokens = computedColorTokens(variant, dark: mode == 'dark');
        expect(tokens.keys, kComputedColorTokens);
        expect(
          {for (final e in tokens.entries) e.key: _hex(e.value.argb)},
          {
            for (final e in _expected[palette.id]![mode]!.entries)
              e.key: _hex(e.value),
          },
          reason: '${palette.id} $mode',
        );
      }
    }
  });

  test('channels Flutter holds unrounded stay as they are', () {
    final unrounded = <String, List<double>>{};
    for (final palette in kConduitPalettes) {
      for (final dark in <bool>[false, true]) {
        final tokens = computedColorTokens(
          palette.variantFor(dark: dark),
          dark: dark,
        );
        for (final MapEntry(key: token, value: colour) in tokens.entries) {
          if (colour == ColorChannels.fromArgb(colour.argb)) continue;
          unrounded['${palette.id}/${dark ? 'dark' : 'light'}/$token'] =
              <double>[colour.a, colour.r, colour.g, colour.b];
        }
      }
    }
    expect(unrounded, _unrounded);
  });

  test('the accent reads as words and shows as a mark on every surface, and is '
      'the primary itself where that does', () {
    for (final palette in kConduitPalettes) {
      for (final dark in <bool>[false, true]) {
        final v = palette.variantFor(dark: dark);
        final tokens = computedColorTokens(v, dark: dark);
        final surfaces = [
          v.background,
          v.card,
          v.popover,
          v.muted,
          v.sidebarBackground,
        ];
        for (final (token, ratio, layers) in [
          ('accentText', 4.5, surfaces),
          ('accentGraphic', 3.0, surfaces),
          (
            'accentTextOnTint',
            4.5,
            [
              for (final layer in surfaces)
                for (final tint in [0.08, 0.12, 0.15])
                  mixColor(layer, v.primary, tint),
            ],
          ),
        ]) {
          double lowest(int color) => layers
              .map((layer) => contrastRatio(color, layer))
              .reduce(math.min);
          final accent = tokens[token]!.argb;
          final reason = '$token, ${palette.id} ${dark ? 'dark' : 'light'}';
          expect(lowest(accent), greaterThanOrEqualTo(ratio), reason: reason);
          if (token != 'accentTextOnTint' && lowest(v.primary) >= ratio) {
            expect(accent, v.primary, reason: reason);
          }
        }
      }
    }
  });

  test('withMinContrast keeps a passing colour and moves a failing one', () {
    final white = ColorChannels.fromArgb(0xFFFFFFFF);
    final passing = ColorChannels.fromArgb(0xFF595959);
    expect(withMinContrast(passing, white, 4.5), same(passing));

    final failing = ColorChannels.fromArgb(0xFFF2B8C6);
    final moved = withMinContrast(failing, white, 4.5);
    expect(moved.contrastWith(white), greaterThanOrEqualTo(4.5));
    expect(moved.argb, isNot(failing.argb));
  });
}

String _hex(int argb) => '0x${argb.toRadixString(16).toUpperCase()}';

/// Every token that is not an exact 8-bit colour, as alpha, red, green and
/// blue from 0 to 1: the overlays' and scrims' alphas and the tertiary text
/// blends. The table below holds what these round to, which is not what
/// Flutter paints and blends, so a channel rounded early would pass there
/// and change the screen.
const Map<String, List<double>> _unrounded = {
  'conduit/light/overlayWeak': [0.08, 0.0, 0.0, 0.0],
  'conduit/light/overlayMedium': [0.16, 0.0, 0.0, 0.0],
  'conduit/light/overlayStrong': [0.32, 0.0, 0.0, 0.0],
  'conduit/light/scrimStrong': [0.32, 0.0, 0.0, 0.0],
  'conduit/dark/textTertiaryTone': [1.0, 0.38745098039215686, 0.38745098039215686, 0.40529411764705886],
  'conduit/dark/overlayWeak': [0.12, 0.9254901960784314, 0.9254901960784314, 0.9254901960784314],
  'conduit/dark/overlayStrong': [0.36, 0.9254901960784314, 0.9254901960784314, 0.9254901960784314],
  'conduit/dark/scrimMedium': [0.5, 0.0, 0.0, 0.0],
  'claude/light/overlayWeak': [0.08, 0.23921568627450981, 0.2235294117647059, 0.1607843137254902],
  'claude/light/overlayMedium': [0.16, 0.23921568627450981, 0.2235294117647059, 0.1607843137254902],
  'claude/light/overlayStrong': [0.32, 0.23921568627450981, 0.2235294117647059, 0.1607843137254902],
  'claude/light/scrimStrong': [0.32, 0.0, 0.0, 0.0],
  'claude/dark/textTertiaryTone': [1.0, 0.5186274509803922, 0.5135294117647059, 0.4801960784313726],
  'claude/dark/overlayWeak': [0.12, 0.7647058823529411, 0.7529411764705882, 0.7137254901960784],
  'claude/dark/overlayStrong': [0.36, 0.7647058823529411, 0.7529411764705882, 0.7137254901960784],
  'claude/dark/scrimMedium': [0.5, 0.0, 0.0, 0.0],
  't3_chat/light/textTertiaryTone': [1.0, 0.6537254901960783, 0.47764705882352937, 0.6674509803921568],
  't3_chat/light/overlayWeak': [0.08, 0.3137254901960784, 0.09411764705882353, 0.32941176470588235],
  't3_chat/light/overlayMedium': [0.16, 0.3137254901960784, 0.09411764705882353, 0.32941176470588235],
  't3_chat/light/overlayStrong': [0.32, 0.3137254901960784, 0.09411764705882353, 0.32941176470588235],
  't3_chat/light/scrimStrong': [0.32, 0.0, 0.0, 0.0],
  't3_chat/dark/textTertiaryTone': [1.0, 0.5411764705882353, 0.5037254901960785, 0.5811764705882354],
  't3_chat/dark/overlayWeak': [0.12, 0.8235294117647058, 0.7686274509803922, 0.8705882352941177],
  't3_chat/dark/overlayStrong': [0.36, 0.8235294117647058, 0.7686274509803922, 0.8705882352941177],
  't3_chat/dark/scrimMedium': [0.5, 0.0, 0.0, 0.0],
  'catppuccin/light/overlayWeak': [0.08, 0.2980392156862745, 0.30980392156862746, 0.4117647058823529],
  'catppuccin/light/overlayMedium': [0.16, 0.2980392156862745, 0.30980392156862746, 0.4117647058823529],
  'catppuccin/light/overlayStrong': [0.32, 0.2980392156862745, 0.30980392156862746, 0.4117647058823529],
  'catppuccin/light/scrimStrong': [0.32, 0.0, 0.0, 0.0],
  'catppuccin/dark/textTertiaryTone': [1.0, 0.45607843137254905, 0.47392156862745105, 0.5605882352941176],
  'catppuccin/dark/overlayWeak': [0.12, 0.803921568627451, 0.8392156862745098, 0.9568627450980393],
  'catppuccin/dark/overlayStrong': [0.36, 0.803921568627451, 0.8392156862745098, 0.9568627450980393],
  'catppuccin/dark/scrimMedium': [0.5, 0.0, 0.0, 0.0],
  'tangerine/light/overlayWeak': [0.08, 0.2, 0.2, 0.2],
  'tangerine/light/overlayMedium': [0.16, 0.2, 0.2, 0.2],
  'tangerine/light/overlayStrong': [0.32, 0.2, 0.2, 0.2],
  'tangerine/light/scrimStrong': [0.32, 0.0, 0.0, 0.0],
  'tangerine/dark/textTertiaryTone': [1.0, 0.453921568627451, 0.4649019607843137, 0.48549019607843136],
  'tangerine/dark/overlayWeak': [0.12, 0.8980392156862745, 0.8980392156862745, 0.8980392156862745],
  'tangerine/dark/overlayStrong': [0.36, 0.8980392156862745, 0.8980392156862745, 0.8980392156862745],
  'tangerine/dark/scrimMedium': [0.5, 0.0, 0.0, 0.0],
};

/// Every palette's computed tokens as `0xAARRGGBB`: the colours the phone
/// draws, and native screens with it. A value that moves here moves on every
/// screen, so change one only on purpose.
const Map<String, Map<String, Map<String, int>>> _expected = {
  'conduit': {
    'light': {
      'neutralTone00': 0xFFFFFFFF,
      'neutralTone10': 0xFFFFFFFF,
      'neutralTone20': 0xFFF4F4F4,
      'neutralTone40': 0xFFF4F4F4,
      'neutralTone60': 0xFF6E6E73,
      'neutralTone80': 0xFF000000,
      'neutralOnSurface': 0xFF000000,
      'textSecondaryTone': 0xFF6E6E73,
      'textTertiaryTone': 0xFF929295,
      'brandTone60': 0xFF000000,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFF000000,
      'accentTextOnTint': 0xFF000000,
      'accentGraphic': 0xFF000000,
      'accentIndigo60': 0xFFF4F4F4,
      'accentOnIndigo60': 0xFF000000,
      'accentTeal60': 0xFFECECEC,
      'statusSuccess60': 0xFF10A37F,
      'statusOnSuccess60': 0xFF000000,
      'statusWarning60': 0xFFF59E0B,
      'statusOnWarning60': 0xFF000000,
      'statusError60': 0xFFE21313,
      'statusOnError60': 0xFFFFFFFF,
      'statusInfo60': 0xFF10A37F,
      'statusOnInfo60': 0xFF000000,
      'overlayWeak': 0x14000000,
      'overlayMedium': 0x29000000,
      'overlayStrong': 0x52000000,
      'scrimMedium': 0x33000000,
      'scrimStrong': 0x52000000,
      'codeBackground': 0xFFF4F4F4,
      'codeBorder': 0xFFE5E5E5,
      'codeText': 0xFF000000,
      'codeAccent': 0xFFECECEC,
    },
    'dark': {
      'neutralTone00': 0xFF000000,
      'neutralTone10': 0xFF000000,
      'neutralTone20': 0xFF141414,
      'neutralTone40': 0xFF1A1A1A,
      'neutralTone60': 0xFF98989F,
      'neutralTone80': 0xFFECECEC,
      'neutralOnSurface': 0xFFECECEC,
      'textSecondaryTone': 0xFF98989F,
      'textTertiaryTone': 0xFF636367,
      'brandTone60': 0xFFECECEC,
      'brandOn60': 0xFF000000,
      'brandOn90': 0xFF000000,
      'accentText': 0xFFECECEC,
      'accentTextOnTint': 0xFFECECEC,
      'accentGraphic': 0xFFECECEC,
      'accentIndigo60': 0xFF1A1A1A,
      'accentOnIndigo60': 0xFFECECEC,
      'accentTeal60': 0xFF232323,
      'statusSuccess60': 0xFF10A37F,
      'statusOnSuccess60': 0xFF000000,
      'statusWarning60': 0xFFF59E0B,
      'statusOnWarning60': 0xFF000000,
      'statusError60': 0xFFEF4444,
      'statusOnError60': 0xFF000000,
      'statusInfo60': 0xFF10A37F,
      'statusOnInfo60': 0xFF000000,
      'overlayWeak': 0x1FECECEC,
      'overlayMedium': 0x33ECECEC,
      'overlayStrong': 0x5CECECEC,
      'scrimMedium': 0x80000000,
      'scrimStrong': 0x99000000,
      'codeBackground': 0xFF1A1A1A,
      'codeBorder': 0xFF1E1E1E,
      'codeText': 0xFFECECEC,
      'codeAccent': 0xFF232323,
    },
  },
  'claude': {
    'light': {
      'neutralTone00': 0xFFFAF9F5,
      'neutralTone10': 0xFFFAF9F5,
      'neutralTone20': 0xFFFAF9F5,
      'neutralTone40': 0xFFEDE9DE,
      'neutralTone60': 0xFF83827D,
      'neutralTone80': 0xFF3D3929,
      'neutralOnSurface': 0xFF3D3929,
      'textSecondaryTone': 0xFF6F6F6A,
      'textTertiaryTone': 0xFF8F8E88,
      'brandTone60': 0xFFC96442,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFFA84E2F,
      'accentTextOnTint': 0xFF95452A,
      'accentGraphic': 0xFFC96442,
      'accentIndigo60': 0xFFE9E6DC,
      'accentOnIndigo60': 0xFF535146,
      'accentTeal60': 0xFFE9E6DC,
      'statusSuccess60': 0xFF4C7A63,
      'statusOnSuccess60': 0xFFFAF9F5,
      'statusWarning60': 0xFFD4A645,
      'statusOnWarning60': 0xFF141413,
      'statusError60': 0xFFB53333,
      'statusOnError60': 0xFFFFFFFF,
      'statusInfo60': 0xFF9C87F5,
      'statusOnInfo60': 0xFF141413,
      'overlayWeak': 0x143D3929,
      'overlayMedium': 0x293D3929,
      'overlayStrong': 0x523D3929,
      'scrimMedium': 0x33000000,
      'scrimStrong': 0x52000000,
      'codeBackground': 0xFFEDE9DE,
      'codeBorder': 0xFFDAD9D4,
      'codeText': 0xFF3D3929,
      'codeAccent': 0xFFE9E6DC,
    },
    'dark': {
      'neutralTone00': 0xFF262624,
      'neutralTone10': 0xFF262624,
      'neutralTone20': 0xFF262624,
      'neutralTone40': 0xFF1B1B19,
      'neutralTone60': 0xFFB7B5A9,
      'neutralTone80': 0xFFC3C0B6,
      'neutralOnSurface': 0xFFC3C0B6,
      'textSecondaryTone': 0xFFB7B5A9,
      'textTertiaryTone': 0xFF84837A,
      'brandTone60': 0xFFD97757,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFFDB7E5F,
      'accentTextOnTint': 0xFFE2977E,
      'accentGraphic': 0xFFD97757,
      'accentIndigo60': 0xFFFAF9F5,
      'accentOnIndigo60': 0xFF30302E,
      'accentTeal60': 0xFF1A1915,
      'statusSuccess60': 0xFF6AA884,
      'statusOnSuccess60': 0xFF1B1B19,
      'statusWarning60': 0xFFE0B456,
      'statusOnWarning60': 0xFF1B1B19,
      'statusError60': 0xFFF15757,
      'statusOnError60': 0xFF262624,
      'statusInfo60': 0xFFB39CFF,
      'statusOnInfo60': 0xFF1B1B19,
      'overlayWeak': 0x1FC3C0B6,
      'overlayMedium': 0x33C3C0B6,
      'overlayStrong': 0x5CC3C0B6,
      'scrimMedium': 0x80000000,
      'scrimStrong': 0x99000000,
      'codeBackground': 0xFF1B1B19,
      'codeBorder': 0xFF3E3E38,
      'codeText': 0xFFC3C0B6,
      'codeAccent': 0xFF1A1915,
    },
  },
  't3_chat': {
    'light': {
      'neutralTone00': 0xFFFAF5FA,
      'neutralTone10': 0xFFFAF5FA,
      'neutralTone20': 0xFFFAF5FA,
      'neutralTone40': 0xFFF6E5F3,
      'neutralTone60': 0xFF834588,
      'neutralTone80': 0xFF501854,
      'neutralOnSurface': 0xFF501854,
      'textSecondaryTone': 0xFF834588,
      'textTertiaryTone': 0xFFA77AAA,
      'brandTone60': 0xFFA84370,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFFA84370,
      'accentTextOnTint': 0xFF903A5F,
      'accentGraphic': 0xFFA84370,
      'accentIndigo60': 0xFFF1C4E6,
      'accentOnIndigo60': 0xFF77347C,
      'accentTeal60': 0xFFF1C4E6,
      'statusSuccess60': 0xFFF4A462,
      'statusOnSuccess60': 0xFF501854,
      'statusWarning60': 0xFFE8C468,
      'statusOnWarning60': 0xFF501854,
      'statusError60': 0xFFAB4347,
      'statusOnError60': 0xFFFFFFFF,
      'statusInfo60': 0xFF6C12B9,
      'statusOnInfo60': 0xFFF8F1F5,
      'overlayWeak': 0x14501854,
      'overlayMedium': 0x29501854,
      'overlayStrong': 0x52501854,
      'scrimMedium': 0x33000000,
      'scrimStrong': 0x52000000,
      'codeBackground': 0xFFF6E5F3,
      'codeBorder': 0xFFEFBDEB,
      'codeText': 0xFF501854,
      'codeAccent': 0xFFF1C4E6,
    },
    'dark': {
      'neutralTone00': 0xFF221D27,
      'neutralTone10': 0xFF221D27,
      'neutralTone20': 0xFF2C2632,
      'neutralTone40': 0xFF28222D,
      'neutralTone60': 0xFFC2B6CF,
      'neutralTone80': 0xFFD2C4DE,
      'neutralOnSurface': 0xFFD2C4DE,
      'textSecondaryTone': 0xFFC2B6CF,
      'textTertiaryTone': 0xFF8A8094,
      'brandTone60': 0xFFA3004C,
      'brandOn60': 0xFFEFC0D8,
      'brandOn90': 0xFFEFC0D8,
      'accentText': 0xFFFF4A9F,
      'accentTextOnTint': 0xFFFF4EA1,
      'accentGraphic': 0xFFE6006B,
      'accentIndigo60': 0xFF362D3D,
      'accentOnIndigo60': 0xFFD4C7E1,
      'accentTeal60': 0xFF463753,
      'statusSuccess60': 0xFFE88C30,
      'statusOnSuccess60': 0xFF181117,
      'statusWarning60': 0xFFAF57DB,
      'statusOnWarning60': 0xFF181117,
      'statusError60': 0xFFCD6878,
      'statusOnError60': 0xFF221D27,
      'statusInfo60': 0xFF934DCB,
      'statusOnInfo60': 0xFFF8F1F5,
      'overlayWeak': 0x1FD2C4DE,
      'overlayMedium': 0x33D2C4DE,
      'overlayStrong': 0x5CD2C4DE,
      'scrimMedium': 0x80000000,
      'scrimStrong': 0x99000000,
      'codeBackground': 0xFF28222D,
      'codeBorder': 0xFF3B3237,
      'codeText': 0xFFD2C4DE,
      'codeAccent': 0xFF463753,
    },
  },
  'catppuccin': {
    'light': {
      'neutralTone00': 0xFFEFF1F5,
      'neutralTone10': 0xFFEFF1F5,
      'neutralTone20': 0xFFFFFFFF,
      'neutralTone40': 0xFFDCE0E8,
      'neutralTone60': 0xFF6C6F85,
      'neutralTone80': 0xFF4C4F69,
      'neutralOnSurface': 0xFF4C4F69,
      'textSecondaryTone': 0xFF67697E,
      'textTertiaryTone': 0xFF828599,
      'brandTone60': 0xFF8839EF,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFF7013E9,
      'accentTextOnTint': 0xFF5F10C6,
      'accentGraphic': 0xFF8839EF,
      'accentIndigo60': 0xFFCCD0DA,
      'accentOnIndigo60': 0xFF4C4F69,
      'accentTeal60': 0xFF04A5E5,
      'statusSuccess60': 0xFF40A02B,
      'statusOnSuccess60': 0xFF000000,
      'statusWarning60': 0xFFFE640B,
      'statusOnWarning60': 0xFF000000,
      'statusError60': 0xFFD20F39,
      'statusOnError60': 0xFFFFFFFF,
      'statusInfo60': 0xFF04A5E5,
      'statusOnInfo60': 0xFF000000,
      'overlayWeak': 0x144C4F69,
      'overlayMedium': 0x294C4F69,
      'overlayStrong': 0x524C4F69,
      'scrimMedium': 0x33000000,
      'scrimStrong': 0x52000000,
      'codeBackground': 0xFFDCE0E8,
      'codeBorder': 0xFFBCC0CC,
      'codeText': 0xFF4C4F69,
      'codeAccent': 0xFF04A5E5,
    },
    'dark': {
      'neutralTone00': 0xFF181825,
      'neutralTone10': 0xFF181825,
      'neutralTone20': 0xFF1E1E2E,
      'neutralTone40': 0xFF292C3C,
      'neutralTone60': 0xFFA6ADC8,
      'neutralTone80': 0xFFCDD6F4,
      'neutralOnSurface': 0xFFCDD6F4,
      'textSecondaryTone': 0xFFA6ADC8,
      'textTertiaryTone': 0xFF74798F,
      'brandTone60': 0xFFCBA6F7,
      'brandOn60': 0xFF1E1E2E,
      'brandOn90': 0xFF1E1E2E,
      'accentText': 0xFFCEAAF7,
      'accentTextOnTint': 0xFFDDC5FA,
      'accentGraphic': 0xFFCBA6F7,
      'accentIndigo60': 0xFF585B70,
      'accentOnIndigo60': 0xFFCDD6F4,
      'accentTeal60': 0xFF89DCEB,
      'statusSuccess60': 0xFFA6E3A1,
      'statusOnSuccess60': 0xFF181825,
      'statusWarning60': 0xFFFAB387,
      'statusOnWarning60': 0xFF181825,
      'statusError60': 0xFFF38BA8,
      'statusOnError60': 0xFF1E1E2E,
      'statusInfo60': 0xFF89DCEB,
      'statusOnInfo60': 0xFF181825,
      'overlayWeak': 0x1FCDD6F4,
      'overlayMedium': 0x33CDD6F4,
      'overlayStrong': 0x5CCDD6F4,
      'scrimMedium': 0x80000000,
      'scrimStrong': 0x99000000,
      'codeBackground': 0xFF292C3C,
      'codeBorder': 0xFF313244,
      'codeText': 0xFFCDD6F4,
      'codeAccent': 0xFF89DCEB,
    },
  },
  'tangerine': {
    'light': {
      'neutralTone00': 0xFFE8EBED,
      'neutralTone10': 0xFFE8EBED,
      'neutralTone20': 0xFFFFFFFF,
      'neutralTone40': 0xFFF9FAFB,
      'neutralTone60': 0xFF6B7280,
      'neutralTone80': 0xFF333333,
      'neutralOnSurface': 0xFF333333,
      'textSecondaryTone': 0xFF606773,
      'textTertiaryTone': 0xFF818693,
      'brandTone60': 0xFFE05D38,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFFAD3B1B,
      'accentTextOnTint': 0xFF9D3619,
      'accentGraphic': 0xFFDA4B22,
      'accentIndigo60': 0xFFF3F4F6,
      'accentOnIndigo60': 0xFF4B5563,
      'accentTeal60': 0xFFD6E4F0,
      'statusSuccess60': 0xFF86A7C8,
      'statusOnSuccess60': 0xFF333333,
      'statusWarning60': 0xFFEEA591,
      'statusOnWarning60': 0xFF333333,
      'statusError60': 0xFFD41212,
      'statusOnError60': 0xFFFFFFFF,
      'statusInfo60': 0xFF334C82,
      'statusOnInfo60': 0xFFFFFFFF,
      'overlayWeak': 0x14333333,
      'overlayMedium': 0x29333333,
      'overlayStrong': 0x52333333,
      'scrimMedium': 0x33000000,
      'scrimStrong': 0x52000000,
      'codeBackground': 0xFFF9FAFB,
      'codeBorder': 0xFFDCDFE2,
      'codeText': 0xFF333333,
      'codeAccent': 0xFFD6E4F0,
    },
    'dark': {
      'neutralTone00': 0xFF1C2433,
      'neutralTone10': 0xFF1C2433,
      'neutralTone20': 0xFF2A3040,
      'neutralTone40': 0xFF2A303E,
      'neutralTone60': 0xFFA3A3A3,
      'neutralTone80': 0xFFE5E5E5,
      'neutralOnSurface': 0xFFE5E5E5,
      'textSecondaryTone': 0xFFA3A3A3,
      'textTertiaryTone': 0xFF74777C,
      'brandTone60': 0xFFE05D38,
      'brandOn60': 0xFFFFFFFF,
      'brandOn90': 0xFFFFFFFF,
      'accentText': 0xFFE67C5E,
      'accentTextOnTint': 0xFFEA9078,
      'accentGraphic': 0xFFE05D38,
      'accentIndigo60': 0xFF2A303E,
      'accentOnIndigo60': 0xFFE5E5E5,
      'accentTeal60': 0xFF2A3656,
      'statusSuccess60': 0xFF86A7C8,
      'statusOnSuccess60': 0xFF1C2433,
      'statusWarning60': 0xFFE6A08F,
      'statusOnWarning60': 0xFF1C2433,
      'statusError60': 0xFFF15757,
      'statusOnError60': 0xFF1C2433,
      'statusInfo60': 0xFF466494,
      'statusOnInfo60': 0xFFE5E5E5,
      'overlayWeak': 0x1FE5E5E5,
      'overlayMedium': 0x33E5E5E5,
      'overlayStrong': 0x5CE5E5E5,
      'scrimMedium': 0x80000000,
      'scrimStrong': 0x99000000,
      'codeBackground': 0xFF2A303E,
      'codeBorder': 0xFF3D4354,
      'codeText': 0xFFE5E5E5,
      'codeAccent': 0xFF2A3656,
    },
  },
};
