/// How a bot's face is drawn when it has no picture: one of seven shapes in
/// its colour, with two eyes. Flutter's `HermesBotAvatar` and the native
/// iPhone sidebar both draw by these rules; the native one runs the shared
/// cases in `test/fixtures/hermes_bot_faces.json`.
library;

import 'dart:math' as math;

/// The shapes a face is drawn as.
enum HermesBotFace { circle, squircle, pill, triangle, hexagon, cloud, drop }

/// The bots' violet, for a colour Hermes does not give as `#rrggbb`.
const int kHermesBotDefaultFaceColor = 0x8b5cf6;

final _hexColor = RegExp(r'^#[0-9a-fA-F]{6}$');

/// The face drawn for [shape] as Hermes names it: a `blobatar` kind (its
/// last `:` part) as its classic shape, one of the seven as itself, and
/// anything else as the circle.
HermesBotFace hermesBotFace(String shape) {
  if (shape.startsWith('blobatar')) {
    return switch (shape.split(':').last) {
      'capsule' => HermesBotFace.pill,
      'cloud' => HermesBotFace.cloud,
      'droplet' => HermesBotFace.drop,
      'hexagon' => HermesBotFace.hexagon,
      'triangle' => HermesBotFace.triangle,
      'round' || 'sun' => HermesBotFace.circle,
      _ => HermesBotFace.squircle,
    };
  }
  return HermesBotFace.values.asNameMap()[shape] ?? HermesBotFace.circle;
}

/// The colours of a room member's face when the connection's roster has no
/// bot for it (`0xrrggbb`); its shape is the squircle.
const List<int> kHermesRoomMemberFaceColors = [
  0x8b5cf6,
  0x0ea5e9,
  0xf97316,
  0x10b981,
  0xec4899,
  0xeab308,
];

/// The colour of room member [profile]'s face when the roster has no bot for
/// it: one of [kHermesRoomMemberFaceColors] by the sum of its UTF-16 code
/// units, so it keeps one. The Mac picks it the same way.
int hermesRoomMemberFaceColor(String profile) =>
    kHermesRoomMemberFaceColors[profile.codeUnits.fold<int>(
          0,
          (sum, unit) => sum + unit,
        ) %
        kHermesRoomMemberFaceColors.length];

/// [hex], `#rrggbb`, as `0xrrggbb`; the bots' violet for anything else.
int hermesBotFaceColor(String hex) => _hexColor.hasMatch(hex)
    ? int.parse(hex.substring(1), radix: 16)
    : kHermesBotDefaultFaceColor;

/// Whether a face of colour [rgb] (`0xrrggbb`) is dark enough for light
/// eyes: its relative luminance, as Flutter's `Color.computeLuminance`
/// gives it, under 0.22.
bool hermesBotFaceIsDark(int rgb) {
  double linear(int channel) {
    final c = channel / 255;
    return c <= 0.03928
        ? c / 12.92
        : math.pow((c + 0.055) / 1.055, 2.4).toDouble();
  }

  final luminance =
      0.2126 * linear((rgb >> 16) & 0xff) +
      0.7152 * linear((rgb >> 8) & 0xff) +
      0.0722 * linear(rgb & 0xff);
  return luminance < 0.22;
}
