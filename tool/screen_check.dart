// Judges a dump of what one running screen shows and prints its layout and
// accessibility defects as text, one per line.
//
//   dart run tool/screen_check.dart <dump.json>
//   dart run tool/screen_check.dart flutter-dump <vm-service-url> <dump.json>
//
// Each UI's debug-only probe writes the dump (AGENTS.md's Verifying section
// says how to take one); `flutter-dump` asks a Flutter debug run for one
// over its VM service and writes it to the path given. A dump holds the
// screen's own labels and layout, which on a real account are private:
// dumps and reports are scratch, never committed, pasted into a pull
// request or attached.
//
// Exit status: 0 with no defects, 1 with any, 64 for a usage error, 65 for
// a dump this cannot read.
//
// The dump, the same from every UI (points, origin at the screen's or the
// window's top left; colours "#RRGGBBAA"; an absent field is unknown, and
// a rule that needs it is skipped):
//
//   {
//     "platform": "ios" | "android" | "mac",
//     "source": "uikit" | "flutter" | "gpui",
//     "screen": {"w": 393, "h": 852},
//     "safeArea": {"top": 59, "left": 0, "bottom": 34, "right": 0},
//     "keyboard": {"x": 0, "y": 516, "w": 393, "h": 336} | null,
//     "scheme": "light" | "dark",
//     "nodes": [{
//       "id": "7", "parent": "3" | null,
//       "kind": "text" | "control" | "scroll" | "container" | "bar",
//       "frame": {"x": 16, "y": 120, "w": 200, "h": 22},
//       "clip": {...},        // the part of frame left by ancestors that clip
//                             // it, scrollers' viewports excepted
//       "hidden": false,      // not drawn: hidden, offstage or transparent
//       "system": true,       // the system's own bar, which places, names
//                             // and hit-tests its items itself, or its own
//                             // control at the size the system gives it
//       "enabled": true,
//       "text": "Invented", "textRect": {...}, "truncated": false,
//       "fontSize": 17, "fontWeight": 400,
//       "fg": "#000000FF",    // the text's colour as drawn
//       "bg": "#FFFFFFFF",    // the colour drawn under the text
//       "tone": "primary" | "secondary" | "tertiary" | "placeholder",
//       "fill": "#F2F2F7FF", "backdrop": "#FFFFFFFF", "edge": false,
//                             // a box's own fill, what lies behind it, and
//                             // whether a border or shadow outlines it
//       "paints": true,       // draws a picture over its whole frame
//       "hit": {"w": 44, "h": 44},   // the area a tap or click lands in
//       "a11y": {"label": "Invented", "role": "button", "exposed": true}
//     }]
//   }
//
// Nodes are listed back to front, as drawn: a later node is in front of an
// earlier one.

import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

/// The smallest tap or click target per platform: Apple's 44 pt, Android's
/// 48 dp, and WCAG 2.5.8's 24 px for a pointer on the Mac.
const Map<String, double> minimumTarget = {'ios': 44, 'android': 48, 'mac': 24};

class ScreenRect {
  const ScreenRect(this.x, this.y, this.w, this.h);

  final double x, y, w, h;

  double get right => x + w;
  double get bottom => y + h;
  double get cx => x + w / 2;
  double get cy => y + h / 2;

  bool holdsPoint(double px, double py) =>
      px >= x && px <= right && py >= y && py <= bottom;

  ScreenRect meet(ScreenRect o) {
    final l = math.max(x, o.x), t = math.max(y, o.y);
    final r = math.min(right, o.right), b = math.min(bottom, o.bottom);
    return ScreenRect(l, t, math.max(0, r - l), math.max(0, b - t));
  }

  @override
  String toString() => '[${_n(x)},${_n(y)} ${_n(w)}×${_n(h)}]';

  static ScreenRect? read(Object? json) {
    if (json is! Map) return null;
    final x = json['x'], y = json['y'], w = json['w'], h = json['h'];
    if (x is! num || y is! num || w is! num || h is! num) return null;
    return ScreenRect(x.toDouble(), y.toDouble(), w.toDouble(), h.toDouble());
  }
}

String _n(double v) => v.round().toString();

bool _sameFrame(ScreenRect a, ScreenRect b) =>
    (a.x - b.x).abs() <= 1 &&
    (a.y - b.y).abs() <= 1 &&
    (a.right - b.right).abs() <= 1 &&
    (a.bottom - b.bottom).abs() <= 1;

final _breaks = RegExp(r'\s*[\r\n\u2028\u2029]+\s*');

/// One defect: its rule, the node's name and frame, and what is wrong.
class Finding {
  const Finding(this.rule, this.name, this.frame, this.detail);

  final String rule;
  final String name;
  final ScreenRect frame;
  final String detail;

  @override
  String toString() =>
      '${rule.padRight(14)} "$name" $frame: $detail'.replaceAll(_breaks, ' ');
}

class _Node {
  _Node(this.json, this.index)
    : id = '${json['id'] ?? index}',
      parent = json['parent'] == null ? null : '${json['parent']}',
      kind = '${json['kind'] ?? 'container'}',
      frame = ScreenRect.read(json['frame']),
      clip = ScreenRect.read(json['clip']),
      text = (json['text'] as String?) ?? '',
      a11y = (json['a11y'] as Map?) ?? const {};

  final Map json;
  final int index;
  final String id;
  final String? parent;
  final String kind;
  final ScreenRect? frame;
  final ScreenRect? clip;
  final String text;
  final Map a11y;

  bool get hidden => json['hidden'] == true;
  bool get enabled => json['enabled'] != false;
  bool get control => kind == 'control';
  String get label => ((a11y['label'] as String?) ?? '').trim();

  String get name {
    final n = label.isNotEmpty ? label : text.trim();
    if (n.isEmpty) return '${json['a11y']?['role'] ?? kind}#$id';
    return n.length > 40 ? '${n.substring(0, 39)}…' : n;
  }

  /// What is presented of its frame.
  ScreenRect? get shown => clip == null ? frame : frame?.meet(clip!);
}

/// The dump's defects, in the order the rules run.
List<Finding> judgeScreen(Map dump) => inspectScreen(dump).found;

/// The dump's defects, and how many texts and controls the rules read.
({List<Finding> found, int judged}) inspectScreen(Map dump) {
  final nodes = [
    for (final (i, n) in ((dump['nodes'] as List?) ?? const []).indexed)
      if (n is Map) _Node(n, i),
  ];
  final byId = {for (final n in nodes) n.id: n};
  Iterable<_Node> ancestors(_Node n) sync* {
    final seen = <String>{};
    for (var p = n.parent; p != null && seen.add(p); p = byId[p]?.parent) {
      final a = byId[p];
      if (a == null) return;
      yield a;
    }
  }

  bool inScroll(_Node n) => ancestors(n).any((a) => a.kind == 'scroll');
  // A system bar (the probe marks it) places, names and hit-tests its items.
  bool inSystemBar(_Node n) =>
      ancestors(n).any((a) => a.kind == 'bar' && a.json['system'] == true);

  // Scrolled partly or wholly out of a scroller it is in, or off the screen
  // inside one: what is cut or not drawn there comes back with a scroll.
  ScreenRect? view;
  bool scrolledOut(_Node n) {
    final frame = n.frame;
    if (frame == null) return false;
    final ports = [
      for (final a in ancestors(n))
        if (a.kind == 'scroll' && a.frame != null) a.frame!,
    ];
    if (ports.isEmpty) return false;
    return [...ports, ?view].any((port) {
      final seen = frame.meet(port);
      return frame.w - seen.w >= 1 || frame.h - seen.h >= 1;
    });
  }

  // A row of a scroller that ends at the scroller's or the screen's top or
  // bottom edge: Flutter gives only the part in view, and the rest scrolls
  // in. A sideways list's cut item is still reported.
  bool cutShort(_Node n) {
    final frame = n.frame;
    // UIKit gives a view's whole frame, cut or not.
    if (frame == null || dump['source'] != 'flutter') return false;
    final ports = [
      for (final a in ancestors(n))
        if (a.kind == 'scroll' && a.frame != null) a.frame!,
    ];
    if (ports.isEmpty) return false;
    return [...ports, ?view].any(
      (port) =>
          (frame.y - port.y).abs() < 1 ||
          (frame.bottom - port.bottom).abs() < 1,
    );
  }

  bool hiddenAt(_Node n) => n.hidden || ancestors(n).any((a) => a.hidden);
  bool disabledAt(_Node n) =>
      !n.enabled || ancestors(n).any((a) => a.control && !a.enabled);

  final platform = '${dump['platform'] ?? 'ios'}';
  final scheme = '${dump['scheme'] ?? 'light'}';
  final screen = ScreenRect.read({
    'x': 0,
    'y': 0,
    ...?(dump['screen'] as Map?),
  });
  view = screen;
  final inset = (dump['safeArea'] as Map?) ?? const {};
  double side(String k) => (inset[k] as num?)?.toDouble() ?? 0;
  final safe = screen == null
      ? null
      : ScreenRect(
          side('left'),
          side('top'),
          screen.w - side('left') - side('right'),
          screen.h - side('top') - side('bottom'),
        );
  final keyboard = ScreenRect.read(dump['keyboard']);
  final minimum = minimumTarget[platform] ?? 44;
  final found = <Finding>[];
  var judged = 0;
  void add(String rule, _Node n, String detail) =>
      found.add(Finding(rule, n.name, n.frame!, detail));

  for (final n in nodes) {
    final frame = n.frame;
    if (frame == null || hiddenAt(n)) continue;
    // Wholly off the screen: a page slid aside, which nobody sees.
    // A box squeezed to nothing has no area to meet, so it goes by where
    // it lies.
    if (screen != null) {
      bool off(double from, double to, double low, double high) =>
          to - from >= 1 ? to <= low || from >= high : to < low || from > high;
      if (off(frame.x, frame.right, screen.x, screen.right) ||
          off(frame.y, frame.bottom, screen.y, screen.bottom)) {
        continue;
      }
    }
    if (n.control || n.text.trim().isNotEmpty) judged++;

    // Text that does not fit.
    if (n.text.trim().isNotEmpty) {
      if (frame.w < 1 || frame.h < 1) {
        add(
          'text-zero',
          n,
          'its box is squeezed to nothing, so none of its text shows',
        );
      } else if (n.json['truncated'] == true) {
        add('text-truncated', n, 'its text is cut short');
      } else if (n.clip != null) {
        // What a scroller or the screen's edge cuts comes back with a
        // scroll; what the clip cuts of the rest does not.
        var need = ScreenRect.read(n.json['textRect']) ?? frame;
        final ports = [
          for (final a in ancestors(n))
            if (a.kind == 'scroll' && a.frame != null) a.frame!,
        ];
        for (final port in [...ports, if (ports.isNotEmpty) ?screen]) {
          need = need.meet(port);
        }
        final seen = need.meet(n.clip!);
        final dw = need.w - seen.w, dh = need.h - seen.h;
        if (need.w > 0 && need.h > 0 && (dw >= 2 || dh >= 2)) {
          add(
            'text-clipped',
            n,
            'a clip cuts ${_n(dw)}×${_n(dh)} pt of its text',
          );
        }
      }
    }

    if (n.control) {
      final at = n.shown ?? frame;
      final scrolls = inScroll(n);
      if (!scrolls && at.w > 0 && at.h > 0) {
        for (final bar in nodes.skip(n.index + 1)) {
          if (bar.kind != 'bar' || bar.frame == null || hiddenAt(bar)) continue;
          if (ancestors(n).contains(bar)) continue;
          if (bar.frame!.holdsPoint(at.cx, at.cy)) {
            add('under-bar', n, 'its middle is under the bar "${bar.name}"');
            break;
          }
        }
        if (keyboard != null && keyboard.holdsPoint(at.cx, at.cy)) {
          add('under-keyboard', n, 'its middle is under the keyboard');
        }
        // A control over the whole safe area, a scrim for one, has room in it.
        final spansSafe =
            safe != null &&
            at.x <= safe.x &&
            at.y <= safe.y &&
            at.right >= safe.right &&
            at.bottom >= safe.bottom;
        if (safe != null && !inSystemBar(n) && !spansSafe) {
          final out = [
            safe.x - at.x,
            safe.y - at.y,
            at.right - safe.right,
            at.bottom - safe.bottom,
          ].reduce(math.max);
          if (out >= 1) {
            add('outside-safe', n, '${_n(out)} pt outside the safe area');
          }
        }
      }

      final hit = n.json['hit'] is Map
          ? ScreenRect.read({'x': 0, 'y': 0, ...n.json['hit'] as Map})
          : frame;
      if (!disabledAt(n) &&
          !inSystemBar(n) &&
          n.json['system'] != true &&
          hit != null &&
          // A cut row's height is not its own; its width still is.
          (cutShort(n) ? hit.w : math.min(hit.w, hit.h)) < minimum - 0.5) {
        add(
          'small-target',
          n,
          '${_n(hit.w)}×${_n(hit.h)} target, under the '
              '${_n(minimum)}×${_n(minimum)} minimum',
        );
      }

      // A control on the very frame of a named control is the same tap
      // target, read with it (Flutter can give a merged one two nodes); so
      // is one that only wraps a named control, with a little padding.
      if (n.a11y['exposed'] != false &&
          n.label.isEmpty &&
          !inSystemBar(n) &&
          !ancestors(n).any(
            (a) =>
                a.control &&
                a.label.isNotEmpty &&
                a.frame != null &&
                _sameFrame(a.frame!, frame),
          ) &&
          !nodes.any(
            (c) =>
                c.control &&
                c.label.isNotEmpty &&
                c.frame != null &&
                !hiddenAt(c) &&
                c.a11y['exposed'] != false &&
                ancestors(c).contains(n) &&
                c.frame!.meet(frame).w >= frame.w * 0.9 &&
                c.frame!.meet(frame).h >= frame.h * 0.9,
          )) {
        add('unnamed', n, 'an interactive control with no accessibility name');
      }
    }

    // A card that does not show against what lies behind it. A box as wide
    // as the screen is a page or a band, not a card.
    final fill = _colour(n.json['fill']),
        backdrop = _colour(n.json['backdrop']);
    if (fill != null &&
        backdrop != null &&
        n.json['edge'] != true &&
        fill[3] > 0 &&
        (screen == null || frame.w < screen.w - 1) &&
        nodes.any((c) => c.parent == n.id) &&
        // A picture laid over the whole box is what shows, not the fill.
        !nodes.any(
          (c) =>
              c.parent == n.id &&
              c.json['paints'] == true &&
              !c.hidden &&
              c.shown != null &&
              _sameFrame(c.shown!, n.shown ?? frame),
        )) {
      final under = _flatten(backdrop, scheme);
      if (_near(_over(fill, under), under, 2)) {
        add(
          'card-invisible',
          n,
          'its fill ${_hex(fill)} is what lies behind it (${_hex(under)}), '
              'with no border or shadow',
        );
      }
    }

    // Contrast (WCAG 1.4.3): 4.5:1, or 3:1 for large text (24 pt, or 18.66
    // pt bold) and the platform's secondary label. Disabled controls, and the
    // platform's tertiary labels and placeholders, are not judged.
    final fg = _colour(n.json['fg']), bg = _colour(n.json['bg']);
    final tone = '${n.json['tone'] ?? 'primary'}';
    if (n.text.trim().isNotEmpty &&
        fg != null &&
        bg != null &&
        !disabledAt(n) &&
        tone != 'tertiary' &&
        tone != 'placeholder') {
      final size = (n.json['fontSize'] as num?)?.toDouble() ?? 0;
      final weight = (n.json['fontWeight'] as num?)?.toDouble() ?? 400;
      final large = size >= 24 || (size >= 18.66 && weight >= 700);
      final need = large || tone == 'secondary' ? 3.0 : 4.5;
      final under = _flatten(bg, scheme);
      final ink = _over(fg, under);
      final got = contrastRatio(ink, under);
      if (got < need - 0.005) {
        add(
          'contrast',
          n,
          '${(got * 10).floor() / 10}:1 (${_hex(ink)} on ${_hex(under)}), '
              'needs $need:1',
        );
      }
    }
  }

  // A control that does not show yet VoiceOver or TalkBack still reaches.
  for (final n in nodes) {
    if (n.control &&
        n.frame != null &&
        hiddenAt(n) &&
        !scrolledOut(n) &&
        n.a11y['exposed'] == true) {
      add(
        'hidden-reachable',
        n,
        'not drawn, yet a screen reader still reaches it',
      );
    }
  }
  return (found: found, judged: judged);
}

/// WCAG's contrast ratio of two opaque sRGB colours (0–255 channels).
double contrastRatio(List<double> a, List<double> b) {
  double lum(List<double> c) {
    double ch(double v) {
      v /= 255;
      return v <= 0.04045
          ? v / 12.92
          : math.pow((v + 0.055) / 1.055, 2.4).toDouble();
    }

    return 0.2126 * ch(c[0]) + 0.7152 * ch(c[1]) + 0.0722 * ch(c[2]);
  }

  final x = lum(a), y = lum(b);
  return (math.max(x, y) + 0.05) / (math.min(x, y) + 0.05);
}

/// "#RRGGBB" or "#RRGGBBAA" as [r, g, b, a], a from 0 to 1.
List<double>? _colour(Object? raw) {
  if (raw is! String) return null;
  final hex = raw.startsWith('#') ? raw.substring(1) : raw;
  if (hex.length != 6 && hex.length != 8) return null;
  final v = int.tryParse(hex, radix: 16);
  if (v == null) return null;
  final rgba = hex.length == 6 ? (v << 8) | 0xFF : v;
  return [
    ((rgba >> 24) & 0xFF).toDouble(),
    ((rgba >> 16) & 0xFF).toDouble(),
    ((rgba >> 8) & 0xFF).toDouble(),
    (rgba & 0xFF) / 255,
  ];
}

List<double> _over(List<double> top, List<double> under) => [
  for (var i = 0; i < 3; i++) top[i] * top[3] + under[i] * (1 - top[3]),
  1,
];

/// A colour that is not opaque, over the scheme's page (white or black).
List<double> _flatten(List<double> c, String scheme) =>
    _over(c, scheme == 'dark' ? const [0, 0, 0, 1] : const [255, 255, 255, 1]);

bool _near(List<double> a, List<double> b, double d) =>
    [0, 1, 2].every((i) => (a[i] - b[i]).abs() <= d);

String _hex(List<double> c) =>
    '#${[for (final v in c.take(3)) v.round().toRadixString(16).padLeft(2, '0')].join()}';

const _usage = '''
Usage:
  dart run tool/screen_check.dart <dump.json>
      Judges a screen dump and prints one defect per line.
  dart run tool/screen_check.dart flutter-dump <vm-service-url> <dump.json>
      Asks a Flutter debug run for a dump (its VM service URL, as `flutter
      run` prints it) and writes it to <dump.json>.

Taking a dump, from a debug build only:
  Flutter       the flutter-dump command above.
  Native iPhone launch the app with `-ConduitScreenDump <dump.json>`, open
                the screen, then post the Darwin notification
                `app.cogwheel.conduit.screen-dump` (on a simulator:
                `xcrun simctl spawn <udid> notifyutil -p <that name>`).
  Mac           run the app with `--probe <file>`, open the window, then
                append the line `screen-dump <dump.json>` to <file> with its
                extension replaced by `.cmd` (/tmp/state.json reads
                /tmp/state.cmd).

Dumps and reports hold the screen's own words and layout, which on a real
account are private: keep them as scratch, outside the repository, and never
commit, paste or attach them.''';

Future<void> main(List<String> args) async {
  if (args.length == 3 && args.first == 'flutter-dump') {
    try {
      final dump = await flutterDump(args[1]);
      File(args[2]).writeAsStringSync(jsonEncode(dump));
      stdout.writeln('wrote ${args[2]}');
    } on Object catch (e) {
      stderr.writeln('screen_check: flutter-dump: $e');
      exitCode = 65;
    }
    return;
  }
  if (args.length != 1 || args.first.startsWith('-')) {
    stderr.writeln(_usage);
    exitCode = 64;
    return;
  }
  final Map dump;
  final List<Finding> found;
  final int judged;
  try {
    final read = jsonDecode(File(args.first).readAsStringSync());
    if (read is! Map || read['nodes'] is! List) {
      throw const FormatException('not a screen dump (no "nodes" list)');
    }
    dump = read;
    (:found, :judged) = inspectScreen(dump);
  } on Object catch (e) {
    stderr.writeln('screen_check: ${args.first}: $e');
    exitCode = 65;
    return;
  }
  final head =
      '${dump['source'] ?? '?'} on ${dump['platform'] ?? '?'} · '
      '${dump['scheme'] ?? '?'} · ${(dump['nodes'] as List).length} nodes';
  // A Flutter screen dumped through UIKit is one such: views, and nothing
  // the rules read.
  if (judged == 0 && found.isEmpty) {
    stdout.writeln(
      '$head: no text or controls on the screen, so nothing was judged',
    );
    exitCode = 1;
    return;
  }
  if (found.isEmpty) {
    stdout.writeln('$head: no defects');
    return;
  }
  stdout.writeln(
    '$head: ${found.length} defect${found.length == 1 ? '' : 's'}',
  );
  for (final f in found) {
    stdout.writeln('  $f');
  }
  exitCode = 1;
}

/// The dump a Flutter debug run gives through its `ext.conduit.screenDump`
/// service extension (lib/platform/screen_dump.dart), over the VM
/// service's HTTP interface.
Future<Map> flutterDump(String serviceUrl) async {
  var base = Uri.parse(serviceUrl.trim());
  if (base.scheme == 'ws' || base.scheme == 'wss') {
    base = base.replace(
      scheme: base.scheme == 'ws' ? 'http' : 'https',
      path: base.path.replaceFirst(RegExp(r'ws/?$'), ''),
    );
  }
  if (!base.path.endsWith('/')) base = base.replace(path: '${base.path}/');
  final client = HttpClient();
  try {
    Future<Map> call(String method, [Map<String, String>? params]) async {
      final uri = base.resolve(method).replace(queryParameters: params);
      final response = await (await client.getUrl(uri)).close();
      final body = jsonDecode(await response.transform(utf8.decoder).join());
      if (body is! Map || body['result'] is! Map) {
        throw StateError('$method: ${body is Map ? body['error'] : body}');
      }
      return body['result'] as Map;
    }

    final vm = await call('getVM');
    final isolates = ((vm['isolates'] as List?) ?? const []).cast<Map>();
    final main = isolates.firstWhere(
      (i) => i['name'] == 'main',
      orElse: () => isolates.isEmpty
          ? throw StateError('the VM has no isolate')
          : isolates.first,
    );
    return await call('ext.conduit.screenDump', {'isolateId': '${main['id']}'});
  } finally {
    client.close(force: true);
  }
}
